#!/usr/bin/env bash
# Run ONCE on the SERVER instance (Ubuntu 24.04). It becomes the k3s control plane and also hosts
# ingress, Prometheus, KEDA and a small image registry. Replaces: kind create cluster.
#   ./ec2_server.sh
set -euo pipefail

SERVER_IP="${SERVER_IP:-$(hostname -I | awk '{print $1}')}"   # PRIVATE ip of this instance
echo "[server] Using private IP ${SERVER_IP}"

sudo apt-get update -y
sudo apt-get install -y --no-install-recommends ca-certificates curl jq git make docker.io
sudo usermod -aG docker "$USER" || true
sudo systemctl enable --now docker

# --- image registry on this machine (all nodes pull the API/frontend images from here)
sudo docker inspect registry >/dev/null 2>&1 || \
  sudo docker run -d --restart=always --name registry -p 5000:5000 registry:2

sudo mkdir -p /etc/rancher/k3s
sudo tee /etc/rancher/k3s/registries.yaml >/dev/null <<YAML
mirrors:
  "${SERVER_IP}:5000":
    endpoint:
      - "http://${SERVER_IP}:5000"
YAML

# --- k3s control plane. Traefik and the bundled metrics-server are disabled on purpose:
#     we install ingress-nginx and the SAME metrics-server settings as the local kind setup
#     (15 s resolution), so the CPU autoscaler behaves as in the earlier runs.
curl -sfL https://get.k3s.io | \
  INSTALL_K3S_EXEC="server --disable traefik --disable metrics-server --tls-san ${SERVER_IP} --write-kubeconfig-mode 644" sh -

# --- helm (needed later by setup_prometheus.sh)
command -v helm >/dev/null || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

kubectl wait --for=condition=Ready node --all --timeout=120s
echo
echo "[server] Done. Give these two values to the other instances:"
echo "  SERVER_IP=${SERVER_IP}"
echo "  TOKEN=$(sudo cat /var/lib/rancher/k3s/server/node-token)"
echo "Log out and back in (docker group) before running ./ec2_deploy.sh"
