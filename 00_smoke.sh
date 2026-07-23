#!/usr/bin/env bash
# 00_smoke：通路验证（URL / 模型 / 流式 / 可选鉴权）
set -euo pipefail

########################################
# 本脚本实验参数（改这里；也可用同名环境变量覆盖）
########################################
ISL="${ISL:-128}"                 # 合成输入长度（token）
OSL="${OSL:-32}"                  # 合成输出长度（token）
CONCURRENCY="${CONCURRENCY:-1}"   # 并发
REQUEST_COUNT="${REQUEST_COUNT:-1}"  # 完成请求数
########################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"

ensure_aiperf
RUN_DIR="$(make_run_dir 00_smoke)"
start_console_log
ART_DIR="${RUN_DIR}/raw/smoke"
mkdir -p "${ART_DIR}"

build_aiperf_common_args "${ART_DIR}"
CMD=(
  profile
  "${AIPERF_COMMON_ARGS[@]}"
  --concurrency "${CONCURRENCY}"
  --request-count "${REQUEST_COUNT}"
  --isl "${ISL}"
  --isl-stddev 0
  --osl "${OSL}"
  --osl-stddev 0
  --extra-inputs "ignore_eos:true"
  --extra-inputs "min_tokens:${OSL}"
)

run_aiperf "${CMD[@]}"

EXPORT_JSON="${ART_DIR}/profile_export_aiperf.json"
META="$(python3 - <<PY
import json, os
print(json.dumps({
  "tag": "smoke",
  "script": "00_smoke",
  "isl": ${ISL},
  "osl": ${OSL},
  "concurrency": ${CONCURRENCY},
  "xpd_label": os.environ.get("XPYD_LABEL", ""),
  "engine_label": os.environ.get("ENGINE_LABEL", ""),
}))
PY
)"
summarize_export "${EXPORT_JSON}" "${RUN_DIR}" "${META}" "00_smoke" 0

echo "[done] results: ${RUN_DIR}"
