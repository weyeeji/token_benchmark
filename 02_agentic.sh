#!/usr/bin/env bash
# 02_agentic：多轮 + 前缀复用；重点看 cached_tokens / kv hit
set -euo pipefail

########################################
# 本脚本实验参数（改这里；也可用同名环境变量覆盖）
########################################
PREFIX_TOKENS="${PREFIX_TOKENS:-32768}"           # Claude Code 冷启动量级前缀
APPEND_TOKENS="${APPEND_TOKENS:-768}"             # 每轮新增 user 输入长度
OSL="${OSL:-256}"                                 # 每轮输出长度
TURNS="${TURNS:-8}"                               # 每会话轮数
MODE="${MODE:-warm_prefix}"                       # warm_prefix：启用 prefix pool
TURN_DELAY_S="${TURN_DELAY_S:-0}"                 # 轮间 think time（秒）
REUSE_LIST="${REUSE_LIST:-0 0.5 0.9}"              # 前缀复用率扫描
CONCURRENCY_LIST="${CONCURRENCY_LIST:-16 32 64}"  # 建议填 01 的 C_max 附近
SLEEP_BETWEEN_S="${SLEEP_BETWEEN_S:-10}"
WARMUP_REQUESTS="${WARMUP_REQUESTS:-8}"
REQUEST_COUNT_FACTOR="${REQUEST_COUNT_FACTOR:-2}" # 会话数近似：factor × concurrency
########################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"

ensure_aiperf
RUN_DIR="$(make_run_dir 02_agentic)"
start_console_log
echo "[run] ${RUN_DIR}"

TURN_DELAY_MS="$(python3 - <<PY
print(int(float("${TURN_DELAY_S}") * 1000))
PY
)"

for REUSE in ${REUSE_LIST}; do
  for C in ${CONCURRENCY_LIST}; do
    CONV_NUM=$((REQUEST_COUNT_FACTOR * C))
    POOL_SIZE="$(python3 - <<PY
reuse=float("${REUSE}")
n=max(1, int("${CONV_NUM}"))
pool=max(1, int(round(n * (1.0 - reuse))))
print(pool)
PY
)"
    TAG="reuse${REUSE}_c${C}"
    ART_DIR="${RUN_DIR}/raw/${TAG}"
    mkdir -p "${ART_DIR}"
    echo "======== ${TAG} prefix=${PREFIX_TOKENS} pool=${POOL_SIZE} turns=${TURNS} ========"

    build_aiperf_common_args "${ART_DIR}"
    CMD=(
      profile
      "${AIPERF_COMMON_ARGS[@]}"
      --concurrency "${C}"
      --request-count "$((CONV_NUM * TURNS))"
      --conversation-num "${CONV_NUM}"
      --session-turns-mean "${TURNS}"
      --session-turns-stddev 0
      --session-turn-delay-mean "${TURN_DELAY_MS}"
      --session-turn-delay-stddev 0
      --connection-reuse-strategy sticky-user-sessions
      --isl "${APPEND_TOKENS}"
      --isl-stddev 0
      --osl "${OSL}"
      --osl-stddev 0
      --extra-inputs "ignore_eos:true"
      --extra-inputs "min_tokens:${OSL}"
    )
    if [[ "${WARMUP_REQUESTS}" != "0" ]]; then
      CMD+=(--warmup-request-count "${WARMUP_REQUESTS}")
    fi

    if [[ "${MODE}" == "warm_prefix" ]]; then
      CMD+=(
        --num-prefix-prompts "${POOL_SIZE}"
        --prefix-prompt-length "${PREFIX_TOKENS}"
      )
    fi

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
  "script": "02_agentic",
  "reuse": float("${REUSE}"),
  "prefix_tokens": ${PREFIX_TOKENS},
  "append_tokens": ${APPEND_TOKENS},
  "osl": ${OSL},
  "turns": ${TURNS},
  "concurrency": ${C},
  "prefix_pool_size": ${POOL_SIZE},
  "mode": "${MODE}",
  "xpd_label": os.environ.get("XPYD_LABEL", ""),
  "engine_label": os.environ.get("ENGINE_LABEL", ""),
}))
PY
)"
    summarize_export "${EXPORT_JSON}" "${RUN_DIR}" "${META}" "02_agentic" 1

    if [[ "${SLEEP_BETWEEN_S}" != "0" ]]; then
      sleep "${SLEEP_BETWEEN_S}"
    fi
  done
done

python3 "${SCRIPT_DIR}/lib/plot_metrics.py" \
  --metrics-csv "${RUN_DIR}/metrics.csv" \
  --out-dir "${RUN_DIR}/image" \
  --mode agentic || true

refresh_summary_md "${RUN_DIR}" "02_agentic" 1 || true

echo "[done] results: ${RUN_DIR}"
echo "[note] 重点看 summary.md 中的 cached_tokens / kv hit；若 client_kv=unavailable 表示入口未返回 cached_tokens。"
