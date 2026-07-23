#!/usr/bin/env bash
# 01_capacity：普通对话容量扫参（按请求数停档）
set -euo pipefail

########################################
# 本脚本实验参数（改这里；也可用同名环境变量覆盖）
########################################
ISL_LIST="${ISL_LIST:-1024 8192}"                 # 普通对话输入长度两档
OSL_LIST="${OSL_LIST:-256 1024}"                  # 普通对话输出长度两档
CONCURRENCY_LIST="${CONCURRENCY_LIST:-1 16 32 64 128 256 512}"
REQUEST_COUNT_FACTOR="${REQUEST_COUNT_FACTOR:-2}" # 每档请求数 ≈ factor × concurrency
WARMUP_REQUESTS="${WARMUP_REQUESTS:-16}"          # warmup 请求数（可改）
SLEEP_BETWEEN_S="${SLEEP_BETWEEN_S:-10}"          # 档间冷却秒
EARLY_STOP="${EARLY_STOP:-0}"                     # 1=破 SLA 后跳过更高并发
ARRIVAL_MODE="${ARRIVAL_MODE:-concurrency}"       # 合成阶段固定 concurrency 摸上限
########################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"

ensure_aiperf
RUN_DIR="$(make_run_dir 01_capacity)"
start_console_log
echo "[run] ${RUN_DIR}"

for ISL in ${ISL_LIST}; do
  for OSL in ${OSL_LIST}; do
    broken=0
    for C in ${CONCURRENCY_LIST}; do
      if [[ "${EARLY_STOP}" == "1" && "${broken}" == "1" ]]; then
        echo "[skip] ISL=${ISL} OSL=${OSL} C=${C} (early stop)"
        continue
      fi

      REQ_COUNT=$((REQUEST_COUNT_FACTOR * C))
      TAG="isl${ISL}_osl${OSL}_c${C}"
      ART_DIR="${RUN_DIR}/raw/${TAG}"
      mkdir -p "${ART_DIR}"

      echo "======== ${TAG} requests=${REQ_COUNT} ========"
      build_aiperf_common_args "${ART_DIR}"
      CMD=(
        profile
        "${AIPERF_COMMON_ARGS[@]}"
        --concurrency "${C}"
        --request-count "${REQ_COUNT}"
        --isl "${ISL}"
        --isl-stddev 0
        --osl "${OSL}"
        --osl-stddev 0
        --extra-inputs "ignore_eos:true"
        --extra-inputs "min_tokens:${OSL}"
      )
      if [[ "${WARMUP_REQUESTS}" != "0" ]]; then
        CMD+=(--warmup-request-count "${WARMUP_REQUESTS}")
      fi
      : "${ARRIVAL_MODE}"

      set +e
      run_aiperf "${CMD[@]}"
      rc=$?
      set -e
      if [[ ${rc} -ne 0 ]]; then
        echo "[warn] aiperf failed rc=${rc} for ${TAG}" >&2
        continue
      fi

      EXPORT_JSON="${ART_DIR}/profile_export_aiperf.json"
      META="$(python3 - <<PY
import json, os
print(json.dumps({
  "tag": "${TAG}",
  "script": "01_capacity",
  "isl": ${ISL},
  "osl": ${OSL},
  "concurrency": ${C},
  "request_count": ${REQ_COUNT},
  "xpd_label": os.environ.get("XPYD_LABEL", ""),
  "engine_label": os.environ.get("ENGINE_LABEL", ""),
}))
PY
)"
      summarize_export "${EXPORT_JSON}" "${RUN_DIR}" "${META}" "01_capacity" 0

      if [[ "${EARLY_STOP}" == "1" ]]; then
        pass="$(python3 - <<PY
import json
rows=json.load(open("${RUN_DIR}/summary.json"))
print("1" if rows[-1].get("sla_pass") else "0")
PY
)"
        if [[ "${pass}" != "1" ]]; then
          broken=1
        fi
      fi

      if [[ "${SLEEP_BETWEEN_S}" != "0" ]]; then
        sleep "${SLEEP_BETWEEN_S}"
      fi
    done
  done
done

python3 "${SCRIPT_DIR}/lib/plot_metrics.py" \
  --metrics-csv "${RUN_DIR}/metrics.csv" \
  --out-dir "${RUN_DIR}/image" \
  --mode capacity || true

refresh_summary_md "${RUN_DIR}" "01_capacity" 0 || true

python3 "${SCRIPT_DIR}/lib/suggest_speedup.py" \
  --metrics-csv "${RUN_DIR}/metrics.csv" \
  --out-json "${RUN_DIR}/speedup_suggestions.json" || true

echo "[done] results: ${RUN_DIR}"
