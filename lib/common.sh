#!/usr/bin/env bash
# Shared helpers for Token Factory benchmark scripts.
# Compatible with bash 3.2+ (macOS /bin/bash).

set -euo pipefail

# Project root = parent of lib/
PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="${PROJECT_DIR}"

_load_config() {
  local cfg="${PROJECT_DIR}/config.env"
  local example="${PROJECT_DIR}/config.env.example"
  if [[ -f "${cfg}" ]]; then
    # shellcheck disable=SC1090
    source "${cfg}"
  elif [[ -f "${example}" ]]; then
    echo "[warn] ${cfg} 不存在，回退加载 config.env.example" >&2
    # shellcheck disable=SC1090
    source "${example}"
  else
    echo "[error] 缺少 config.env / config.env.example" >&2
    exit 1
  fi
}

_load_config

: "${DYNAMO_URL:?请在 config.env 中设置 DYNAMO_URL}"
: "${MODEL:=GLM-5.2}"
: "${API_KEY:=}"
: "${ENDPOINT_TYPE:=chat}"
: "${TTFT_P99_MS:=500}"
: "${TPOT_P99_MS:=50}"
: "${RESULTS_ROOT:=./outputs}"
: "${TRACES_DIR:=./traces}"
: "${REQUEST_TIMEOUT_S:=600}"
: "${TOKENIZER:=builtin}"
: "${USE_LEGACY_MAX_TOKENS:=1}"
: "${USE_SERVER_TOKEN_COUNT:=0}"
: "${RANDOM_SEED:=42}"
: "${UI_TYPE:=none}"
: "${WORKERS_MAX:=}"
: "${XPYD_LABEL:=}"
: "${ENGINE_LABEL:=}"
: "${CLUSTER_NOTE:=}"

# Resolve relative paths against project root
case "${RESULTS_ROOT}" in
  /*) ;;
  *) RESULTS_ROOT="${PROJECT_DIR}/${RESULTS_ROOT#./}" ;;
esac
case "${TRACES_DIR}" in
  /*) ;;
  *) TRACES_DIR="${PROJECT_DIR}/${TRACES_DIR#./}" ;;
esac

ensure_aiperf() {
  if ! command -v aiperf >/dev/null 2>&1; then
    if [[ -x "${REPO_ROOT}/.venv/bin/aiperf" ]]; then
      # shellcheck disable=SC1091
      source "${REPO_ROOT}/.venv/bin/activate"
    else
      echo "[error] 未找到 aiperf。请先: python3 -m venv .venv && source .venv/bin/activate && pip install aiperf" >&2
      exit 1
    fi
  fi
}

make_run_dir() {
  local script_id="$1"
  local ts
  ts="$(date +%Y%m%d_%H%M%S)"
  RUN_DIR="${RESULTS_ROOT}/${script_id}/${ts}"
  mkdir -p "${RUN_DIR}/raw" "${RUN_DIR}/image" "${RUN_DIR}/logs"
  echo "${RUN_DIR}"
}

# Tee subsequent stdout/stderr to RUN_DIR/logs/console.log (and keep printing to terminal).
# Call once after make_run_dir.
start_console_log() {
  if [[ -z "${RUN_DIR:-}" ]]; then
    echo "[error] start_console_log: RUN_DIR 未设置" >&2
    return 1
  fi
  if [[ -n "${_CONSOLE_LOG_STARTED:-}" ]]; then
    return 0
  fi
  mkdir -p "${RUN_DIR}/logs"
  CONSOLE_LOG="${RUN_DIR}/logs/console.log"
  _CONSOLE_LOG_STARTED=1
  export CONSOLE_LOG
  # shellcheck disable=SC2094
  exec > >(tee -a "${CONSOLE_LOG}") 2>&1
  echo "[log] console -> ${CONSOLE_LOG}"
}

# Populate global array AIPERF_COMMON_ARGS for a given artifact directory.
build_aiperf_common_args() {
  local artifact_dir="$1"
  AIPERF_COMMON_ARGS=(
    --model "${MODEL}"
    --url "${DYNAMO_URL}"
    --endpoint-type "${ENDPOINT_TYPE}"
    --streaming
    --request-timeout-seconds "${REQUEST_TIMEOUT_S}"
    --tokenizer "${TOKENIZER}"
    --random-seed "${RANDOM_SEED}"
    --artifact-dir "${artifact_dir}"
    --export-level summary
    --no-auto-plot
    --no-gpu-telemetry
    --no-server-metrics
    --ui "${UI_TYPE}"
    --goodput "time_to_first_token:${TTFT_P99_MS} inter_token_latency:${TPOT_P99_MS}"
  )

  if [[ -n "${API_KEY}" ]]; then
    AIPERF_COMMON_ARGS+=(--api-key "${API_KEY}")
  fi
  if [[ "${USE_LEGACY_MAX_TOKENS}" == "1" ]]; then
    AIPERF_COMMON_ARGS+=(--use-legacy-max-tokens)
  fi
  if [[ "${USE_SERVER_TOKEN_COUNT}" == "1" ]]; then
    AIPERF_COMMON_ARGS+=(--use-server-token-count)
  fi
  if [[ -n "${WORKERS_MAX}" ]]; then
    AIPERF_COMMON_ARGS+=(--workers-max "${WORKERS_MAX}")
  fi
}

run_aiperf() {
  ensure_aiperf
  # Redact api-key value in console echo only.
  local _echo=()
  local _prev=""
  local _a
  for _a in "$@"; do
    if [[ "${_prev}" == "--api-key" ]]; then
      _echo+=("<redacted>")
    else
      _echo+=("${_a}")
    fi
    _prev="${_a}"
  done
  echo "[aiperf] ${_echo[*]}"
  aiperf "$@"
}

summarize_export() {
  local export_json="$1"
  local run_dir="$2"
  local meta_json="$3"
  local title="$4"
  local highlight_kv="${5:-0}"
  if [[ "${highlight_kv}" == "1" ]]; then
    python3 "${PROJECT_DIR}/lib/summarize.py" \
      --export-json "${export_json}" \
      --run-dir "${run_dir}" \
      --meta-json "${meta_json}" \
      --ttft-p99-ms "${TTFT_P99_MS}" \
      --tpot-p99-ms "${TPOT_P99_MS}" \
      --title "${title}" \
      --highlight-kv
  else
    python3 "${PROJECT_DIR}/lib/summarize.py" \
      --export-json "${export_json}" \
      --run-dir "${run_dir}" \
      --meta-json "${meta_json}" \
      --ttft-p99-ms "${TTFT_P99_MS}" \
      --tpot-p99-ms "${TPOT_P99_MS}" \
      --title "${title}"
  fi
}

# Re-write summary.md after plots so image/*.png are embedded.
refresh_summary_md() {
  local run_dir="$1"
  local title="$2"
  local highlight_kv="${3:-0}"
  if [[ "${highlight_kv}" == "1" ]]; then
    python3 "${PROJECT_DIR}/lib/summarize.py" \
      --refresh-md \
      --run-dir "${run_dir}" \
      --title "${title}" \
      --ttft-p99-ms "${TTFT_P99_MS}" \
      --tpot-p99-ms "${TPOT_P99_MS}" \
      --highlight-kv
  else
    python3 "${PROJECT_DIR}/lib/summarize.py" \
      --refresh-md \
      --run-dir "${run_dir}" \
      --title "${title}" \
      --ttft-p99-ms "${TTFT_P99_MS}" \
      --tpot-p99-ms "${TPOT_P99_MS}"
  fi
}

export PROJECT_DIR REPO_ROOT RESULTS_ROOT TRACES_DIR
export DYNAMO_URL MODEL API_KEY ENDPOINT_TYPE
export TTFT_P99_MS TPOT_P99_MS REQUEST_TIMEOUT_S
export TOKENIZER USE_LEGACY_MAX_TOKENS USE_SERVER_TOKEN_COUNT RANDOM_SEED UI_TYPE WORKERS_MAX
export XPYD_LABEL ENGINE_LABEL CLUSTER_NOTE
