#!/usr/bin/env bash
# Run on the SERVER instance AFTER all agents have joined (kubectl get nodes shows them Ready).
# The multi-node equivalent of setup.sh: builds the images, pushes them to the local registry,
# installs ingress-nginx + metrics-server, deploys the app (API on app nodes, database on the
# db node) and seeds the database.   Repo root = the folder containing api/ frontend/ k8s/.
#   ./ec2_deploy.sh
#   RENDER_ONLY=true ./ec2_deploy.sh     # only write .rendered-k8s-ec2/ (for checking)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -d "${REPO_ROOT}/api" ] || REPO_ROOT="$(cd "${REPO_ROOT}/.." && pwd)"
RENDER_DIR="${REPO_ROOT}/.rendered-k8s-ec2"
SERVER_IP="${SERVER_IP:-$(hostname -I | awk '{print $1}')}"
DB_PASSWORD="${DB_PASSWORD:-scheduler_pass}"
DATABASE_URL="${DATABASE_URL:-postgresql+psycopg2://scheduler:${DB_PASSWORD}@db.scheduling.svc.cluster.local:5432/scheduling}"
if git -C "${REPO_ROOT}" rev-parse --short HEAD >/dev/null 2>&1; then
  BUILD_TAG="exp-$(git -C "${REPO_ROOT}" rev-parse --short HEAD)"; else BUILD_TAG="exp-local"; fi
REGISTRY="${SERVER_IP}:5000"
API_IMAGE="${REGISTRY}/scheduling-api:${BUILD_TAG}"
FRONTEND_IMAGE="${REGISTRY}/scheduling-frontend:${BUILD_TAG}"

# ---------------------------------------------------------------- render manifests
rm -rf "${RENDER_DIR}"; mkdir -p "${RENDER_DIR}"
cp "${REPO_ROOT}/k8s/"*.yaml "${RENDER_DIR}/"
sed -i "s|yourusername/scheduling-api:v1|${API_IMAGE}|g" "${RENDER_DIR}/20-api.yaml"
sed -i 's|value: "true"     # exposes /api/load/cpu for experiment E4; set "false" otherwise|value: "false"|g' "${RENDER_DIR}/20-api.yaml"
sed -i "s|yourusername/scheduling-frontend:v1|${FRONTEND_IMAGE}|g" "${RENDER_DIR}/30-frontend.yaml"

python3 - "${RENDER_DIR}" <<'PY'
import sys
from pathlib import Path
d = Path(sys.argv[1])

# bounded DB pool per pod (same as setup.sh)
p = d / "20-api.yaml"; t = p.read_text()
if "DB_POOL_SIZE" not in t:
    t = t.replace("            - name: ENABLE_LOAD_ENDPOINTS",
                  '            - name: DB_POOL_SIZE\n              value: "6"\n'
                  '            - name: DB_MAX_OVERFLOW\n              value: "4"\n'
                  "            - name: ENABLE_LOAD_ENDPOINTS", 1)
    p.write_text(t)

# pin API pods to the app nodes and the database to the db node (those nodes are tainted)
def pin(fname, role):
    p = d / fname; t = p.read_text()
    block = (f"      nodeSelector:\n        role: {role}\n      tolerations:\n"
             f"        - key: dedicated\n          operator: Equal\n          value: {role}\n"
             f"          effect: NoSchedule\n      containers:\n")
    assert t.count("      containers:\n") == 1, fname
    p.write_text(t.replace("      containers:\n", block, 1))
pin("20-api.yaml", "app")
pin("10-postgres.yaml", "db")
PY
echo "[deploy] Rendered manifests in ${RENDER_DIR} (images ${API_IMAGE})"
[ "${RENDER_ONLY:-false}" = "true" ] && exit 0

# ---------------------------------------------------------------- nodes present?
for role in app db; do
  [ "$(kubectl get nodes -l role=${role} --no-headers 2>/dev/null | wc -l)" -ge 1 ] || \
    { echo "[deploy] ERROR: no node with role=${role} has joined yet (kubectl get nodes --show-labels)." >&2; exit 1; }
done

# ---------------------------------------------------------------- build + push images
docker build -t "localhost:5000/scheduling-api:${BUILD_TAG}" "${REPO_ROOT}/api"
docker build -t "localhost:5000/scheduling-frontend:${BUILD_TAG}" "${REPO_ROOT}/frontend"
docker push "localhost:5000/scheduling-api:${BUILD_TAG}"
docker push "localhost:5000/scheduling-frontend:${BUILD_TAG}"

# ---------------------------------------------------------------- ingress-nginx (NodePort 30080)
kubectl apply -f https://raw.githubusercontent.com/kubernetes/ingress-nginx/main/deploy/static/provider/baremetal/deploy.yaml
kubectl -n ingress-nginx patch svc ingress-nginx-controller --type=strategic \
  -p '{"spec":{"ports":[{"port":80,"nodePort":30080}]}}'
kubectl wait --namespace ingress-nginx --for=condition=ready pod \
  --selector=app.kubernetes.io/component=controller --timeout=180s

# ---------------------------------------------------------------- metrics-server (same flags as setup.sh)
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch -n kube-system deployment metrics-server --type='json' -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"},
  {"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--metric-resolution=15s"}
]'
kubectl -n kube-system rollout status deployment/metrics-server --timeout=180s

# ---------------------------------------------------------------- the app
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

API_POD="$(kubectl -n scheduling get pod -l app=api --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')"
kubectl -n scheduling exec "${API_POD}" -- python seed.py --reset --users 50 --events-per-user 40 --seed 42

echo
echo "[deploy] Ready. On the LOAD instance use:  export BASE_URL=http://${SERVER_IP}:30080"
kubectl get pods -n scheduling -o wide
