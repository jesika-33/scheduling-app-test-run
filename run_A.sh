#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RENDER_DIR="${REPO_ROOT}/.rendered-k8s"
RESULTS_DIR="${REPO_ROOT}/results"
mkdir -p "${RESULTS_DIR}"

RUN_ID="${1:-runA_$(date +%Y%m%d_%H%M%S)}"
RUN_DIR="${RESULTS_DIR}/${RUN_ID}"
mkdir -p "${RUN_DIR}"

TS_CSV="${RESULTS_DIR}/time-series.csv"
if [ ! -f "${TS_CSV}" ]; then
  echo "timestamp_utc,run_id,policy,elapsed_s,phase,desired_replicas,ready_replicas,hpa_current_cpu_pct,total_cpu_millicores,avg_cpu_millicores,k6_vus,http_reqs_rate,http_req_duration_p95_ms,http_req_failed_rate" >"${TS_CSV}"
fi

BASE_URL="${BASE_URL:-http://127.0.0.1:8080}"
MAX_USER_ID="${MAX_USER_ID:-50}"

# Reseed before each run so booking conflicts/state do not drift across repetitions
API_POD="$(kubectl -n scheduling get pod -l app=api -o jsonpath='{.items[0].metadata.name}')"
kubectl -n scheduling exec "${API_POD}" -- python seed.py --reset --users "${MAX_USER_ID}" --events-per-user 40 --seed 42 >/dev/null

# Enforce pure HPA policy and start from 2 ready replicas
kubectl delete scaledobject -n scheduling --all --ignore-not-found=true >/dev/null 2>&1 || true
kubectl apply -f "${RENDER_DIR}/50-hpa-cpu.yaml"
kubectl -n scheduling scale deployment/api --replicas=2
kubectl -n scheduling wait --for=condition=ready pod -l app=api --timeout=120s

# Shortened cooldown: 25s @ 10 VUs -> 60s @ 200 VUs -> 20s @ 10 VUs (105s total)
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

  // ~20% booking creation requests using future timestamps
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
    // 201 created or 409 slot conflict are expected valid outcomes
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
  HPA_CPU="$(kubectl -n scheduling get hpa api-cpu -o jsonpath='{.status.currentCPUUtilizationPercentage}' 2>/dev/null || echo "")"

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

  echo "${TS_UTC},${RUN_ID},HPA_CPU_70,${ELAPSED},${PHASE},${DESIRED},${READY},${HPA_CPU},${TOTAL_MC},${AVG_MC},,,,,," >>"${TS_CSV}"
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

echo "${END_UTC},${RUN_ID},HPA_CPU_70,105,run_summary,${FINAL_DESIRED},${FINAL_READY},,,,0,${RPS_RATE},${P95_MS},${FAIL_RATE}" >>"${TS_CSV}"

echo "[run_A] Finished ${RUN_ID}. Data written to ${TS_CSV} and ${RUN_DIR}"
