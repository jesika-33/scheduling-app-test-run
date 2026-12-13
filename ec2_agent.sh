#!/usr/bin/env bash
# Run on every APP and DB instance. Joins the cluster as a dedicated node:
#   SERVER_IP=10.0.1.10 TOKEN=K10... ./ec2_agent.sh app     # API pods only
#   SERVER_IP=10.0.1.10 TOKEN=K10... ./ec2_agent.sh db      # PostgreSQL only
# The taint keeps everything else (Prometheus, KEDA, ingress...) off these nodes, so the API
# nodes run only API pods, and the database node runs only the database.
set -euo pipefail
ROLE="${1:?usage: ec2_agent.sh app|db}"
: "${SERVER_IP:?set SERVER_IP (private IP of the server)}"
: "${TOKEN:?set TOKEN (printed by ec2_server.sh)}"
case "${ROLE}" in app|db) ;; *) echo "role must be app or db" >&2; exit 1 ;; esac

sudo mkdir -p /etc/rancher/k3s
sudo tee /etc/rancher/k3s/registries.yaml >/dev/null <<YAML
mirrors:
  "${SERVER_IP}:5000":
    endpoint:
      - "http://${SERVER_IP}:5000"
YAML

curl -sfL https://get.k3s.io | \
  K3S_URL="https://${SERVER_IP}:6443" K3S_TOKEN="${TOKEN}" \
  INSTALL_K3S_EXEC="agent --node-label role=${ROLE} --node-taint dedicated=${ROLE}:NoSchedule" sh -
echo "[agent] Joined as role=${ROLE}. Check on the server: kubectl get nodes --show-labels"
