#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESULTS_DIR="${REPO_ROOT}/results"
TS_CSV="${RESULTS_DIR}/time-series.csv"

if [ ! -f "${TS_CSV}" ]; then
  echo "[summarize] No time-series CSV found at ${TS_CSV}" >&2
  exit 1
fi

python3 - <<'PY' "${RESULTS_DIR}" "${TS_CSV}"
import csv
import json
import math
import statistics
import sys
from collections import defaultdict
from pathlib import Path

results_dir = Path(sys.argv[1])
ts_path = Path(sys.argv[2])

runs = defaultdict(lambda: {
    "policy": "",
    "samples": [],
    "summary_row": None,
})

with ts_path.open(newline="") as f:
    reader = csv.DictReader(f)
    for row in reader:
        run_id = (row.get("run_id") or "").strip()
        if not run_id:
            continue
        policy = (row.get("policy") or "").strip()
        phase = (row.get("phase") or "").strip()
        runs[run_id]["policy"] = policy or runs[run_id]["policy"]

        if phase == "run_summary":
            runs[run_id]["summary_row"] = row
        else:
            def to_float(val):
                try:
                    return float(val) if val not in (None, "") else None
                except ValueError:
                    return None

            runs[run_id]["samples"].append({
                "elapsed_s": to_float(row.get("elapsed_s")) or 0.0,
                "phase": phase,
                "desired": to_float(row.get("desired_replicas")) or 0.0,
                "ready": to_float(row.get("ready_replicas")) or 0.0,
                "total_cpu_mc": to_float(row.get("total_cpu_millicores")),
                "avg_cpu_mc": to_float(row.get("avg_cpu_millicores")),
            })

per_run_rows = []
for run_id, data in sorted(runs.items()):
    policy = data["policy"]
    samples = sorted(data["samples"], key=lambda s: s["elapsed_s"])
    srow = data["summary_row"] or {}

    init_desired = samples[0]["desired"] if samples else 0.0
    spike_samples = [s for s in samples if s["phase"] == "spike_200vu"]

    # RQ1: time from spike start (25s) to first desired replica increase above initial
    first_scale_elapsed = None
    for s in spike_samples:
        if s["desired"] > init_desired:
            first_scale_elapsed = s["elapsed_s"]
            break
    time_to_scale_s = (
        round(max(0.0, first_scale_elapsed - 25.0), 1)
        if first_scale_elapsed is not None
        else None
    )

    max_desired = max((s["desired"] for s in samples), default=0.0)
    max_ready = max((s["ready"] for s in samples), default=0.0)
    min_ready_spike = min((s["ready"] for s in spike_samples), default=0.0) if spike_samples else 0.0

    # RQ3: approximate replica-seconds & pod-minutes using elapsed deltas
    replica_seconds = 0.0
    cpu_mc_seconds = 0.0
    for i in range(len(samples)):
        cur = samples[i]
        if i + 1 < len(samples):
            dt = max(0.0, samples[i + 1]["elapsed_s"] - cur["elapsed_s"])
        else:
            dt = 2.0
        replica_seconds += cur["ready"] * dt
        if cur["total_cpu_mc"] is not None:
            cpu_mc_seconds += cur["total_cpu_mc"] * dt

    pod_minutes = replica_seconds / 60.0
    avg_total_cpu_mc = (
        statistics.mean([s["total_cpu_mc"] for s in samples if s["total_cpu_mc"] is not None])
        if any(s["total_cpu_mc"] is not None for s in samples)
        else 0.0
    )
    peak_total_cpu_mc = max(
        (s["total_cpu_mc"] for s in samples if s["total_cpu_mc"] is not None),
        default=0.0,
    )

    # RQ2: pull from k6-summary.json if present, falling back to run_summary CSV row
    k6_path = results_dir / run_id / "k6-summary.json"
    rps = p95_ms = p99_ms = max_ms = fail_rate = None
    if k6_path.exists():
        k6 = json.loads(k6_path.read_text())
        m = k6.get("metrics", {})
        rps = m.get("http_reqs", {}).get("rate")
        dur = m.get("http_req_duration", {})
        p95_ms = dur.get("p(95)")
        p99_ms = dur.get("p(99)")
        max_ms = dur.get("max")
        fail_rate = m.get("http_req_failed", {}).get("value")

    if rps is None and srow.get("http_reqs_rate"):
        rps = float(srow["http_reqs_rate"])
    if p95_ms is None and srow.get("http_req_duration_p95_ms"):
        p95_ms = float(srow["http_req_duration_p95_ms"])
    if fail_rate is None and srow.get("http_req_failed_rate"):
        fail_rate = float(srow["http_req_failed_rate"])

    per_run_rows.append({
        "run_id": run_id,
        "policy": policy,
        "samples": len(samples),
        "rq1_time_to_scale_s": "" if time_to_scale_s is None else time_to_scale_s,
        "rq1_max_desired": int(max_desired),
        "rq1_max_ready": int(max_ready),
        "rq1_min_ready_spike": int(min_ready_spike),
        "rq2_rps": round(rps, 2) if rps is not None else "",
        "rq2_p95_ms": round(p95_ms, 2) if p95_ms is not None else "",
        "rq2_p99_ms": round(p99_ms, 2) if p99_ms is not None else "",
        "rq2_max_ms": round(max_ms, 1) if max_ms is not None else "",
        "rq2_fail_rate": round(fail_rate, 4) if fail_rate is not None else "",
        "rq3_pod_minutes": round(pod_minutes, 2),
        "rq3_avg_total_cpu_mc": round(avg_total_cpu_mc, 1),
        "rq3_peak_total_cpu_mc": int(peak_total_cpu_mc),
    })

run_out = results_dir / "summary_by_run.csv"
run_fields = list(per_run_rows[0].keys()) if per_run_rows else []
with run_out.open("w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=run_fields)
    w.writeheader()
    w.writerows(per_run_rows)

by_policy = defaultdict(list)
for r in per_run_rows:
    by_policy[r["policy"]].append(r)

def mean_or_blank(rows, key):
    vals = [float(r[key]) for r in rows if r[key] != ""]
    return round(statistics.mean(vals), 2) if vals else ""

policy_rows = []
for policy, rows in sorted(by_policy.items()):
    policy_rows.append({
        "policy": policy,
        "runs": len(rows),
        "rq1_mean_time_to_scale_s": mean_or_blank(rows, "rq1_time_to_scale_s"),
        "rq1_mean_max_desired": mean_or_blank(rows, "rq1_max_desired"),
        "rq1_mean_max_ready": mean_or_blank(rows, "rq1_max_ready"),
        "rq2_mean_rps": mean_or_blank(rows, "rq2_rps"),
        "rq2_mean_p95_ms": mean_or_blank(rows, "rq2_p95_ms"),
        "rq2_mean_fail_rate": (
            round(statistics.mean([float(r["rq2_fail_rate"]) for r in rows if r["rq2_fail_rate"] != ""]), 4)
            if any(r["rq2_fail_rate"] != "" for r in rows)
            else ""
        ),
        "rq3_mean_pod_minutes": mean_or_blank(rows, "rq3_pod_minutes"),
        "rq3_mean_avg_cpu_mc": mean_or_blank(rows, "rq3_avg_total_cpu_mc"),
        "rq3_mean_peak_cpu_mc": mean_or_blank(rows, "rq3_peak_total_cpu_mc"),
    })

pol_out = results_dir / "summary_by_policy.csv"
pol_fields = list(policy_rows[0].keys()) if policy_rows else []
with pol_out.open("w", newline="") as f:
    w = csv.DictWriter(f, fieldnames=pol_fields)
    w.writeheader()
    w.writerows(policy_rows)

print("=== SUMMARY BY RUN ===")
for r in per_run_rows:
    print(
        f"{r['run_id']:14s} | {r['policy']:12s} | "
        f"scale_t={str(r['rq1_time_to_scale_s']):>5s}s max_des={r['rq1_max_desired']:2d} max_rdy={r['rq1_max_ready']:2d} | "
        f"rps={str(r['rq2_rps']):>6s} p95={str(r['rq2_p95_ms']):>7s}ms fail={str(r['rq2_fail_rate']):>6s} | "
        f"pod_min={r['rq3_pod_minutes']:>5.2f} peak_cpu={r['rq3_peak_total_cpu_mc']:4d}m"
    )

print("\n=== SUMMARY BY POLICY ===")
for r in policy_rows:
    print(
        f"{r['policy']:12s} (n={r['runs']}) | "
        f"mean_scale_t={str(r['rq1_mean_time_to_scale_s']):>5s}s mean_max_rdy={str(r['rq1_mean_max_ready']):>4s} | "
        f"mean_rps={str(r['rq2_mean_rps']):>6s} mean_p95={str(r['rq2_mean_p95_ms']):>7s}ms mean_fail={str(r['rq2_mean_fail_rate']):>6s} | "
        f"mean_pod_min={str(r['rq3_mean_pod_minutes']):>5.2f} mean_peak_cpu={str(r['rq3_mean_peak_cpu_mc']):>6s}m"
    )

print(f"\nWrote {run_out} and {pol_out}")
PY
