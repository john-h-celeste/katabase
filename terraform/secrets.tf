resource "random_password" "db" {
	length  = 32
	special = false          # don't allow characters that can break .env or something else
}

resource "google_secret_manager_secret" "db" {
	secret_id = "postgres-password"
	replication { 
		auto {} 
	}
	depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "db" {
	secret      = google_secret_manager_secret.db.id
	secret_data = random_password.db.result
}

# account can read this one secret and nothing else
resource "google_secret_manager_secret_iam_member" "vm_reads_db" {
	secret_id = google_secret_manager_secret.db.id
	role      = "roles/secretmanager.secretAccessor"
	member    = "serviceAccount:${google_service_account.vm.email}"
}

# grafana

resource "random_password" "grafana" {
  length  = 24
  special = false
}

resource "google_secret_manager_secret" "grafana_password" {
  secret_id = "grafana-admin-password"
  replication {
    auto {}
  }
  depends_on = [google_project_service.apis]
}

resource "google_secret_manager_secret_version" "grafana_password" {
  secret      = google_secret_manager_secret.grafana_password.id
  secret_data = random_password.grafana.result
}

resource "google_secret_manager_secret_iam_member" "grafana_password_vm" {
  secret_id = google_secret_manager_secret.grafana_password.id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.vm.email}"
}