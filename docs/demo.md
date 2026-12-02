[These are commands for the live demo]

```bash
proj=<id>
bash ./demo.sh "$proj" --only wait # wait until the site and model are ready
bash ./demo.sh "$proj" --only rag # ask the known question, show the cited sources and the chunk count
bash ./demo.sh "$proj" --only tests # smoke, frontend load, AI load (1/5/10 users) and failover
bash ./demo.sh "$proj" --only autoscale # heavy load until the web tier reaches 6 containers
bash ./demo.sh "$proj" --only ratelimit # 429 proof, run from outside the VM
bash ./demo.sh "$proj" --only security # firewall rules, /metrics returns 404
bash ./demo.sh "$proj" --only snapshot # LVM snapshot: create, verify, status, remove
bash ./demo.sh "$proj" --only oom # 64 MB limit, container tries 300 MB, gets killed
bash ./demo.sh "$proj" --only alert # stops web1 and waits for the Prometheus alert to fire
bash ./demo.sh "$proj" --only reboot # hard reset of the VM, then checks everything came back
bash ./demo.sh "$proj" --only results # copies the test logs from the VM into tests/results
```