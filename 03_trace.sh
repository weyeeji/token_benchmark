#!/usr/bin/env bash
# 03_trace：真实 Mooncake / Bailian trace 缩放回放验收
set -euo pipefail

########################################
# 本脚本实验参数（改这里；也可用同名环境变量覆盖）
########################################
CHAT_TRACE="${CHAT_TRACE:-chat/mooncake_trace.jsonl}"
CHAT_TYPE="${CHAT_TYPE:-mooncake_trace}"
AGENTIC_TRACE="${AGENTIC_TRACE:-agentic/qwen_coder_blksz_16.jsonl}"
AGENTIC_TYPE="${AGENTIC_TYPE:-bailian_trace}"
SPEEDUP_LIST="${SPEEDUP_LIST:-0.5 1.0 1.2}"
REPLAY_DURATION_S="${REPLAY_DURATION_S:-600}"
MAX_REQUESTS="${MAX_REQUESTS:-0}"
FIXED_SCHEDULE="${FIXED_SCHEDULE:-1}"
SLEEP_BETWEEN_S="${SLEEP_BETWEEN_S:-10}"
TRACE_KINDS="${TRACE_KINDS:-chat,agentic}"
########################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"

# fixed-schedule 下多 worker 偶发卡在 records 处理；默认收敛为 1（须在 source 之后，避免被 config.env 清空）
WORKERS_MAX="${WORKERS_MAX:-1}"
export WORKERS_MAX

ensure_aiperf
RUN_DIR="$(make_run_dir 03_trace)"
start_console_log
echo "[run] ${RUN_DIR}"
bash "${SCRIPT_DIR}/lib/fetch_trace.sh" all

resolve_trace() {
  local rel="$1"
  case "${rel}" in
    /*) echo "${rel}" ;;
    *) echo "${TRACES_DIR}/${rel}" ;;
  esac
}

run_one() {
  local kind="$1"
  local rel="$2"
  local dtype="$3"
  local speedup="$4"
  local path
  path="$(resolve_trace "${rel}")"
  if [[ ! -s "${path}" ]]; then
    echo "[error] missing trace: ${path}" >&2
    return 1
  fi

  local tag="${kind}_sp${speedup}"
  local art="${RUN_DIR}/raw/${tag}"
  mkdir -p "${art}"
  echo "======== ${tag} file=${path} duration=${REPLAY_DURATION_S}s ========"

  build_aiperf_common_args "${art}"
  # NOTE: avoid `local arr=(...)` for bash 3.2 compatibility
  _TRACE_CMD=(
    profile
    "${AIPERF_COMMON_ARGS[@]}"
    --input-file "${path}"
    --custom-dataset-type "${dtype}"
    --synthesis-speedup-ratio "${speedup}"
    --benchmark-duration "${REPLAY_DURATION_S}"
  )
  if [[ "${FIXED_SCHEDULE}" == "1" ]]; then
    _TRACE_CMD+=(--fixed-schedule --fixed-schedule-auto-offset)
  else
    _TRACE_CMD+=(--no-fixed-schedule --concurrency 1)
  fi
  if [[ "${MAX_REQUESTS}" != "0" ]]; then
    _TRACE_CMD+=(--request-count "${MAX_REQUESTS}")
  fi

  set +e
  run_aiperf "${_TRACE_CMD[@]}"
  _rc=$?
  set -e
  if [[ "${_rc}" -ne 0 ]]; then
    echo "[warn] aiperf failed rc=${_rc} for ${tag}" >&2
    return 0
  fi

  export_json="${art}/profile_export_aiperf.json"
  meta="$(python3 - <<PY
import json, os
print(json.dumps({
  "tag": "${tag}",
  "script": "03_trace",
  "trace_kind": "${kind}",
  "trace_type": "${dtype}",
  "speedup": float("${speedup}"),
  "replay_duration_s": int("${REPLAY_DURATION_S}"),
  "max_requests": int("${MAX_REQUESTS}"),
  "xpd_label": os.environ.get("XPYD_LABEL", ""),
  "engine_label": os.environ.get("ENGINE_LABEL", ""),
}))
PY
)"
  summarize_export "${export_json}" "${RUN_DIR}" "${meta}" "03_trace" 1

  if [[ "${SLEEP_BETWEEN_S}" != "0" ]]; then
    sleep "${SLEEP_BETWEEN_S}"
  fi
}

OLDIFS="${IFS}"
IFS=','
for kind in ${TRACE_KINDS}; do
  IFS="${OLDIFS}"
  kind="$(echo "${kind}" | tr -d ' ')"
  for SP in ${SPEEDUP_LIST}; do
    case "${kind}" in
      chat)
        run_one "chat" "${CHAT_TRACE}" "${CHAT_TYPE}" "${SP}"
        ;;
      agentic)
        run_one "agentic" "${AGENTIC_TRACE}" "${AGENTIC_TYPE}" "${SP}"
        ;;
      *)
        echo "[warn] unknown TRACE_KINDS entry: ${kind}" >&2
        ;;
    esac
  done
  IFS=','
done
IFS="${OLDIFS}"

python3 "${SCRIPT_DIR}/lib/plot_metrics.py" \
  --metrics-csv "${RUN_DIR}/metrics.csv" \
  --out-dir "${RUN_DIR}/image" \
  --mode trace || true

refresh_summary_md "${RUN_DIR}" "03_trace" 1 || true

echo "[done] results: ${RUN_DIR}"
