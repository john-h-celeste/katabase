#!/usr/bin/env bash

set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

if [ -z "${STARTUP_LOGGING:-}" ]; then
	exec > >(tee -a /var/log/startup.log) 2>&1
fi

APP_DIR="/opt/ha-rag"

# gets the repo of the specified branch
meta() {
	curl -sf -H 'Metadata-Flavor: Google' "http://metadata.google.internal/computeMetadata/v1/instance/attributes/$1" || echo "$2"
}

REPO_URL="$(meta repo-url 'https://github.com/john-h-celeste/katabase.git')"
REPO_BRANCH="$(meta repo-branch main)"

# used for debugging
log() {
	echo "[startup] $(date -Is) $*"
}

# main function that installs docker upon startup (and auto-updates if possible)
install_docker() {
	# see if docker was installed or not
	if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
		log "Docker already installed, skipping"
		return
	fi # side-note: this was weird lol

	log "Installing Docker"
	. /etc/os-release # returns the os id (debian, ubutunu, etc) and VERSION_CODENAME to the shell
	apt-get -o DPkg::Lock::Timeout=120 update -y
	apt-get -o DPkg::Lock::Timeout=120 install -y ca-certificates curl gnupg git
	install -m 0755 -d /etc/apt/keyrings
	curl -fsSL "https://download.docker.com/linux/${ID}/gpg" -o /etc/apt/keyrings/docker.asc
	chmod a+r /etc/apt/keyrings/docker.asc
	echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${ID} ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
	apt-get -o DPkg::Lock::Timeout=120 update -y
	apt-get -o DPkg::Lock::Timeout=120 install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
	systemctl enable --now docker
}

# keeps the gcp up-to-date with the main github repo
sync_repo() {
	apt-get -o DPkg::Lock::Timeout=120 install -y git
	if [ -d "$APP_DIR/.git" ]; then
    	git -C "$APP_DIR" fetch origin "$REPO_BRANCH" && git -C "$APP_DIR" checkout -B "$REPO_BRANCH" "origin/$REPO_BRANCH" && git -C "$APP_DIR" reset --hard "origin/$REPO_BRANCH"
  	else
    	git clone -b "$REPO_BRANCH" "$REPO_URL" "$APP_DIR"
  	fi
}

# sets up the 
# (used google gemini to assist with this part since it was confusing -ymani)
setup_lvm() {
	apt-get -o DPkg::Lock::Timeout=120 install -y lvm2
	DISK=/dev/disk/by-id/google-data-disk

	# create physical volume and volume group (only if missing)
	vgs data_vg >/dev/null 2>&1 || { pvcreate "$DISK"; vgcreate data_vg "$DISK"; }

	# leave free space in the VG for the snapshot
	lvs data_vg/db     >/dev/null 2>&1 || lvcreate -L 10G -n db     data_vg
	lvs data_vg/models >/dev/null 2>&1 || lvcreate -L 20G -n models data_vg

	# formats only if there's no filesystem yet
	for lv in db models; do
		blkid "/dev/data_vg/$lv" >/dev/null 2>&1 || mkfs.ext4 "/dev/data_vg/$lv"
	done

	# persistent mounts via /etc/fstab
	mkdir -p /data/db /models
	grep -q '/dev/data_vg/db' /etc/fstab || echo '/dev/data_vg/db /data/db ext4 defaults,nofail 0 2' >> /etc/fstab
	grep -q '/dev/data_vg/models' /etc/fstab || echo '/dev/data_vg/models /models ext4 defaults,nofail 0 2' >> /etc/fstab
	mountpoint -q /data/db || mount /data/db
	mountpoint -q /models  || mount /models
}

# fetches the secrets from the gcp secret manager
fetch_secret() {
	local name="$1" value token project
	if value=$(gcloud secrets versions access latest --secret="$name" 2>/dev/null) && [ -n "$value" ]; then
    	printf '%s' "$value"
    	return 0
  	fi

	token=$(curl -s -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token" | python3 -c 'import sys,json; print(json.load(sys.stdin)["access_token"])')
  	project=$(curl -s -H "Metadata-Flavor: Google" "http://metadata.google.internal/computeMetadata/v1/project/project-id")
	curl -s -H "Authorization: Bearer $token" "https://secretmanager.googleapis.com/v1/projects/${project}/secrets/${name}/versions/latest:access" | python3 -c 'import sys,json,base64; print(base64.b64decode(json.load(sys.stdin)["payload"]["data"]).decode(), end="")'
}

write_env() {
	local env_file="$APP_DIR/docker/.env" pg grafana
  	pg=$(fetch_secret postgres-password)
  	grafana=$(fetch_secret grafana-admin-password)

  	if [ -z "$pg" ] || [ -z "$grafana" ]; then
    	log "could not read secrets from Secret Manager"
    	exit 1
  	fi

  	umask 077
  	cat > "$env_file" <<EOF
POSTGRES_PASSWORD=$pg
GRAFANA_PASSWORD=$grafana
EOF
	chmod 600 "$env_file"
	log "Wrote .env"
}

# LOADING THE MODELS
# ==================================================================================
# stages the models into the /models volume so that they are available for use
stage_models() {
  	local OLLAMA_IMAGE="ollama/ollama:0.40.17"
  	local MODELS=("llama3.2:3b" "nomic-embed-text")

  	docker rm -f ollama-stage >/dev/null 2>&1 || true
  	docker run -d --name ollama-stage -e OLLAMA_MODELS=/models -v /models:/models "$OLLAMA_IMAGE"

  	for _ in $(seq 1 30); do
		docker exec ollama-stage ollama list >/dev/null 2>&1 && break
		sleep 2
	done

	for m in "${MODELS[@]}"; do
    	if docker exec ollama-stage ollama list | grep -q "^${m}"; then
      		log "Model ${m} already staged"
    	else
      		log "Pulling ${m}"
      		docker exec ollama-stage ollama pull "$m"
		fi
	done

	docker rm -f ollama-stage
}

start_stack() {
  	cd "${APP_DIR}/docker"
  	docker compose up -d --build

  	log "Waiting for database"
  	for _ in $(seq 1 60); do
		[ "$(docker inspect -f '{{.State.Health.Status}}' rag-db 2>/dev/null)" = "healthy" ] && return
		sleep 5
	done
	log "ERROR: database did not become healthy"; exit 1
}

# wait until both inference replicas are healthy (see docker/inference/ready.sh)
wait_inference() {
	log "Waiting for the inference replicas to load the models and answer a test prompt"
	local c
	for c in inference1 inference2; do
		for _ in $(seq 1 120); do
			[ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" = "healthy" ] && break
			sleep 5
		done
		if [ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" != "healthy" ]; then
			log "WARNING: $c is not healthy yet"
		fi
	done
	log "Finished waiting for the inference replicas"
}

# load the documents please....
run_ingest() {
	cd "${APP_DIR}/docker"
	local attempt
	for attempt in 1 2 3 4 5 6; do
		docker rm -f rag-ingest >/dev/null 2>&1 || true
		if docker compose --profile tools run --rm --build ingest; then
			log "Ingest finished"
			return 0
		fi
		log "Ingest attempt $attempt failed; retrying in 30s"
		sleep 30
	done
	log "ERROR: ingest failed after 6 attempts"; exit 1
}

install_autoscaler() {
	mkdir -p /etc/ha-rag/nginx
  	cat > /etc/systemd/system/ha-autoscale.service << EOF
[Unit]
Description=HA RAG web autoscaler
After=docker.service
Requires=docker.service

[Service]
ExecStart=/bin/bash /opt/ha-rag/scripts/autoscale.sh run
Restart=always

[Install]
WantedBy=multi-user.target
EOF
  	systemctl daemon-reload
  	systemctl enable ha-autoscale
  	systemctl restart ha-autoscale
}

# ==================================================================================

# main function that runs when the script is ran
main() {
	log "Startup begin"
	sync_repo
	install_docker
	setup_lvm
	write_env
	# log "after env"
	stage_models
	# log "hellooooooo"
	bash "$APP_DIR/scripts/autoscale.sh" init # run the init function (still debugging this)
	start_stack
	install_autoscaler
	wait_inference
	run_ingest
	log "Startup done"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main; fi