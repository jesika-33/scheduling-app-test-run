#!/usr/bin/env bash
# Run ONCE on the LOAD instance (the one that runs k6 and the run_*.sh scripts).
#   SERVER_IP=10.0.1.10 ./ec2_loadgen.sh
# Afterwards, copy the kubeconfig from the server (one command, printed at the end).
set -euo pipefail
: "${SERVER_IP:?set SERVER_IP (private IP of the server)}"
K6_VERSION="${K6_VERSION:-v0.54.0}"; KUBECTL_VERSION="${KUBECTL_VERSION:-v1.31.2}"
ARCH="$(dpkg --print-architecture)"

sudo apt-get update -y
sudo apt-get install -y --no-install-recommends ca-certificates curl jq git make tar
command -v kubectl >/dev/null || { curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" -o /tmp/kubectl && sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl; }
command -v helm >/dev/null || curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
if ! command -v k6 >/dev/null; then
  curl -fsSL "https://github.com/grafana/k6/releases/download/${K6_VERSION}/k6-${K6_VERSION}-linux-${ARCH}.tar.gz" -o /tmp/k6.tar.gz
  tar -xzf /tmp/k6.tar.gz -C /tmp && sudo install -m 0755 "/tmp/k6-${K6_VERSION}-linux-${ARCH}/k6" /usr/local/bin/k6
fi

grep -q "BASE_URL=http://${SERVER_IP}:30080" ~/.bashrc || echo "export BASE_URL=http://${SERVER_IP}:30080" >> ~/.bashrc
echo
echo "[load] Installed. Now copy the kubeconfig (replace USER/KEY as needed):"
echo "  mkdir -p ~/.kube && scp -i KEY.pem ubuntu@${SERVER_IP}:/etc/rancher/k3s/k3s.yaml ~/.kube/config"
echo "  sed -i 's/127.0.0.1/${SERVER_IP}/' ~/.kube/config"
echo "  source ~/.bashrc && kubectl get nodes && curl -s \$BASE_URL/api/users | head -c 200"
