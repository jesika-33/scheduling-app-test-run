#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-sched-exp}"
RENDER_DIR="${REPO_ROOT}/.rendered-k8s"
DB_PASSWORD="${DB_PASSWORD:-scheduler_pass}"
DATABASE_URL="${DATABASE_URL:-postgresql+psycopg2://scheduler:${DB_PASSWORD}@db.scheduling.svc.cluster.local:5432/scheduling}"
REBUILD_NO_CACHE="${REBUILD_NO_CACHE:-false}"

if git -C "${REPO_ROOT}" rev-parse --short HEAD >/dev/null 2>&1; then
  BUILD_TAG="exp-$(git -C "${REPO_ROOT}" rev-parse --short HEAD)"
else
  BUILD_TAG="exp-local"
fi

API_IMAGE="scheduling-api:${BUILD_TAG}"
FRONTEND_IMAGE="scheduling-frontend:${BUILD_TAG}"

if ! kind get clusters | grep -qx "${CLUSTER_NAME}"; then
  cat <<'EOF' >/tmp/kind-config.yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    kubeadmConfigPatches:
      - |
        kind: InitConfiguration
        nodeRegistration:
          kubeletExtraArgs:
            node-labels: "ingress-ready=true"
    extraPortMappings:
      - containerPort: 80
        hostPort: 8080
        protocol: TCP
EOF
  kind create cluster --name "${CLUSTER_NAME}" --config /tmp/kind-config.yaml
  rm -f /tmp/kind-config.yaml
fi

kubectl config use-context "kind-${CLUSTER_NAME}"

kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/kind/deploy.yaml
kubectl wait --namespace ingress-nginx \
  --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller \
  --timeout=180s

kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch -n kube-system deployment metrics-server --type='json' -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"},
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--metric-resolution=15s"}
]'
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

BUILD_FLAGS=()
if [ "${REBUILD_NO_CACHE}" = "true" ]; then
  BUILD_FLAGS+=(--no-cache)
fi

docker build "${BUILD_FLAGS[@]}" -t "${API_IMAGE}" "${REPO_ROOT}/api"
docker build "${BUILD_FLAGS[@]}" -t "${FRONTEND_IMAGE}" "${REPO_ROOT}/frontend"
kind load docker-image "${API_IMAGE}" "${FRONTEND_IMAGE}" --name "${CLUSTER_NAME}"

rm -rf "${RENDER_DIR}"
mkdir -p "${RENDER_DIR}"
cp "${REPO_ROOT}/k8s/"*.yaml "${RENDER_DIR}/"

sed -i "s|yourusername/scheduling-api:v1|${API_IMAGE}|g" "${RENDER_DIR}/20-api.yaml"
sed -i 's|value: "true"     # exposes /api/load/cpu for experiment E4; set "false" otherwise|value: "false"|g' "${RENDER_DIR}/20-api.yaml"
sed -i "s|yourusername/scheduling-frontend:v1|${FRONTEND_IMAGE}|g" "${RENDER_DIR}/30-frontend.yaml"

# Keep per-pod DB pool bounded so up to 10 API pods cannot exhaust Postgres connections
python3 - <<PY
from pathlib import Path
p = Path("${RENDER_DIR}/20-api.yaml")
text = p.read_text()
extra_env = """            - name: DB_POOL_SIZE
              value: "6"
            - name: DB_MAX_OVERFLOW
              value: "4"
"""
if "DB_POOL_SIZE" not in text:
    text = text.replace("            - name: ENABLE_LOAD_ENDPOINTS", extra_env + "            - name: ENABLE_LOAD_ENDPOINTS", 1)
p.write_text(text)
PY

kubectl apply -f "${RENDER_DIR}/00-namespace.yaml"
kubectl -n scheduling create secret generic db-credentials \
  --from-literal=POSTGRES_PASSWORD="${DB_PASSWORD}" \
  --from-literal=DATABASE_URL="${DATABASE_URL}" \
  --dry-run=client -o yaml | kubectl apply -f -

kubectl apply -f "${RENDER_DIR}/10-postgres.yaml"
kubectl -n scheduling rollout status deployment/db --timeout=180s

kubectl apply -f "${RENDER_DIR}/20-api.yaml"
kubectl apply -f "${RENDER_DIR}/30-frontend.yaml"
kubectl apply -f "${RENDER_DIR}/40-ingress.yaml"

kubectl -n scheduling rollout status deployment/api --timeout=180s
kubectl -n scheduling rollout status deployment/frontend --timeout=180s

API_POD="$(kubectl -n scheduling get pod -l app=api -o jsonpath='{.items[0].metadata.name}')"
kubectl -n scheduling exec "${API_POD}" -- python seed.py --reset --users 50 --events-per-user 40 --seed 42

echo "[setup] Ready (${API_IMAGE}, ${FRONTEND_IMAGE}) at http://localhost:8080"
