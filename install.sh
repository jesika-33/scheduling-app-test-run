#!/usr/bin/env bash
set -euo pipefail

KIND_VERSION="${KIND_VERSION:-v0.24.0}"
KUBECTL_VERSION="${KUBECTL_VERSION:-v1.31.2}"
K6_VERSION="${K6_VERSION:-v0.54.0}"

echo "[install] Updating apt packages and installing dependencies..."
sudo apt-get update -y
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg lsb-release jq git make tar

if ! command -v docker >/dev/null 2>&1; then
  echo "[install] Installing Docker Engine..."
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  sudo chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
    $(. /etc/os-release && echo "$VERSION_CODENAME") stable" |
    sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
  sudo apt-get update -y
  sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  sudo usermod -aG docker "$USER" || true
fi

if ! command -v kubectl >/dev/null 2>&1; then
  echo "[install] Installing kubectl ${KUBECTL_VERSION}..."
  ARCH="$(dpkg --print-architecture)"
  curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${ARCH}/kubectl" -o /tmp/kubectl
  sudo install -m 0755 /tmp/kubectl /usr/local/bin/kubectl
  rm -f /tmp/kubectl
fi

if ! command -v kind >/dev/null 2>&1; then
  echo "[install] Installing kind ${KIND_VERSION}..."
  ARCH="$(dpkg --print-architecture)"
  curl -fsSL "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${ARCH}" -o /tmp/kind
  sudo install -m 0755 /tmp/kind /usr/local/bin/kind
  rm -f /tmp/kind
fi

if ! command -v k6 >/dev/null 2>&1; then
  echo "[install] Installing k6 ${K6_VERSION}..."
  ARCH="$(dpkg --print-architecture)"
  case "$ARCH" in
  amd64) K6_ARCH="amd64" ;;
  arm64) K6_ARCH="arm64" ;;
  *)
    echo "Unsupported architecture: $ARCH"
    exit 1
    ;;
  esac
  curl -fsSL "https://github.com/grafana/k6/releases/download/${K6_VERSION}/k6-${K6_VERSION}-linux-${K6_ARCH}.tar.gz" -o /tmp/k6.tar.gz
  tar -xzf /tmp/k6.tar.gz -C /tmp
  sudo install -m 0755 "/tmp/k6-${K6_VERSION}-linux-${K6_ARCH}/k6" /usr/local/bin/k6
  rm -rf /tmp/k6.tar.gz "/tmp/k6-${K6_VERSION}-linux-${K6_ARCH}"
fi

echo "[install] Complete. If added to 'docker' group, re-login or run 'newgrp docker' before setup.sh."
