#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RENDER_DIR="${REPO_ROOT}/.rendered-k8s"
RESULTS_DIR="${REPO_ROOT}/results"
mkdir -p "${RESULTS_DIR}"

RUN_ID="${1:-runC_$(date +%Y%m%d_%H%M%S)}"
RUN_DIR="${RESULTS_DIR}/${RUN_ID}"
mkdir -p "${RUN_DIR}"

TS_CSV="${RESULTS_DIR}/time-series.csv"
if [ ! -f "${TS_CSV}" ]; then
  echo "timestamp_utc,run_id,policy,elapsed_s,phase,desired_replicas,ready_replicas,hpa_current_cpu_pct,total_cpu_millicores,avg_cpu_millicores,k6_vus,http_reqs_rate,http_req_duration_p95_ms,http_req_failed_rate" >"${TS_CSV}"
fi

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
MAX_USER_ID="${MAX_USER_ID:-50}"
STATIC_REPLICAS="${STATIC_REPLICAS:-2}"
POLICY_NAME="STATIC_${STATIC_REPLICAS}"

# Remove any active autoscalers so replicas remain strictly static
kubectl delete hpa -n scheduling --all --ignore-not-found=true >/dev/null 2>&1 || true
kubectl delete scaledobject -n scheduling --all --ignore-not-found=true >/dev/null 2>&1 || true

# Reseed deterministically so each run starts from identical DB state
API_POD="$(kubectl -n scheduling get pod -l app=api -o jsonpath='{.items[0].metadata.name}')"
kubectl -n scheduling exec "${API_POD}" -- python seed.py --reset --users "${MAX_USER_ID}" --events-per-user 40 --seed 42 >/dev/null

# Pin deployment to static replica count and wait until ready
kubectl -n scheduling scale deployment/api --replicas="${STATIC_REPLICAS}"
kubectl -n scheduling wait --for=condition=ready pod -l app=api --timeout=120s

# Same 105s workload profile as run_A.sh: 25s @ 10 VUs -> 60s @ 200 VUs -> 20s @ 10 VUs
cat <<EOF >"${RUN_DIR}/spike.js"
import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  scenarios: {
    burst_test: {
      executor: 'ramping-vus',
      startVUs: 10,
      stages: [
        { duration: '25s', target: 10 },
        { duration: '60s', target: 200 },
        { duration: '20s', target: 10 },
      ],
      gracefulRampDown: '5s',
    },
  },
  thresholds: {},
};

const BASE_URL = '${BASE_URL}';
const MAX_USER = Number('${MAX_USER_ID}');

function randInt(min, max) {
  return Math.floor(Math.random() * (max - min + 1)) + min;
}

export default function () {
  const userId = randInt(1, MAX_USER);
  const resAvail = http.get(\`\${BASE_URL}/api/availability?user_id=\${userId}&slot_minutes=60\`);
  check(resAvail, { 'availability 200': (r) => r.status === 200 });

  if (Math.random() < 0.2) {
    const guestId = randInt(1, MAX_USER);
    const hostId = guestId === userId ? (userId === MAX_USER ? 1 : userId + 1) : userId;
    const offsetHours = randInt(24, 240);
    const startDt = new Date(Date.now() + offsetHours * 3600 * 1000);
    startDt.setUTCMinutes(0, 0, 0);
    const endDt = new Date(startDt.getTime() + 60 * 60 * 1000);

    const payload = JSON.stringify({
      host_id: hostId,
      guest_id: guestId,
      start_time: startDt.toISOString(),
      end_time: endDt.toISOString(),
    });
    const resBook = http.post(\`\${BASE_URL}/api/bookings\`, payload, {
      headers: { 'Content-Type': 'application/json' },
    });
    check(resBook, { 'booking 201 or 409': (r) => r.status === 201 || r.status === 409 });
  }

  sleep(0.1);
}
EOF

K6_SUMMARY_JSON="${RUN_DIR}/k6-summary.json"
k6 run --summary-export="${K6_SUMMARY_JSON}" "${RUN_DIR}/spike.js" >"${RUN_DIR}/k6.log" 2>&1 &
K6_PID=$!

START_EPOCH="$(date +%s)"
while kill -0 "${K6_PID}" 2>/dev/null; do
  NOW_EPOCH="$(date +%s)"
  ELAPSED=$((NOW_EPOCH - START_EPOCH))
  TS_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  if [ "${ELAPSED}" -lt 25 ]; then
    PHASE="warmup_10vu"
  elif [ "${ELAPSED}" -lt 85 ]; then
    PHASE="spike_200vu"
  else
    PHASE="cooldown_10vu"
  fi

  DESIRED="$(kubectl -n scheduling get deployment api -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
  READY="$(kubectl -n scheduling get deployment api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
  READY="${READY:-0}"

  TOTAL_MC=0
  POD_COUNT=0
  while IFS= read -r line; do
    CPU_RAW="$(echo "$line" | awk '{print $2}')"
    if [[ "$CPU_RAW" =~ ^[0-9]+m$ ]]; then
      MC="${CPU_RAW%m}"
      TOTAL_MC=$((TOTAL_MC + MC))
      POD_COUNT=$((POD_COUNT + 1))
    fi
  done < <(kubectl -n scheduling top pods -l app=api --no-headers 2>/dev/null || true)

  if [ "${POD_COUNT}" -gt 0 ]; then
    AVG_MC=$((TOTAL_MC / POD_COUNT))
  else
    AVG_MC=0
  fi

  # hpa_current_cpu_pct intentionally blank for static control
  echo "${TS_UTC},${RUN_ID},${POLICY_NAME},${ELAPSED},${PHASE},${DESIRED},${READY},,${TOTAL_MC},${AVG_MC},,,,,," >>"${TS_CSV}"
  sleep 2
done

wait "${K6_PID}" || true

RPS_RATE="$(jq -r '.metrics.http_reqs.rate // 0' "${K6_SUMMARY_JSON}")"
P95_MS="$(jq -r '.metrics.http_req_duration["p(95)"] // 0' "${K6_SUMMARY_JSON}")"
FAIL_RATE="$(jq -r '.metrics.http_req_failed.value // 0' "${K6_SUMMARY_JSON}")"
END_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
FINAL_DESIRED="$(kubectl -n scheduling get deployment api -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
FINAL_READY="$(kubectl -n scheduling get deployment api -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
FINAL_READY="${FINAL_READY:-0}"

echo "${END_UTC},${RUN_ID},${POLICY_NAME},105,run_summary,${FINAL_DESIRED},${FINAL_READY},,,,0,${RPS_RATE},${P95_MS},${FAIL_RATE}" >>"${TS_CSV}"

echo "[run_C] Finished ${RUN_ID}. Data written to ${TS_CSV} and ${RUN_DIR}"
