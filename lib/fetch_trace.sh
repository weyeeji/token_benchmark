#!/usr/bin/env bash
# Ensure Mooncake / Bailian traces exist locally (local-first, then download).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/common.sh"

MOONCAKE_PATH="${TRACES_DIR}/chat/mooncake_trace.jsonl"
QWEN_PATH="${TRACES_DIR}/agentic/qwen_coder_blksz_16.jsonl"

MOONCAKE_URLS=(
  "https://raw.githubusercontent.com/kvcache-ai/Mooncake/main/docs/assets/mooncake_trace.jsonl"
  "https://huggingface.co/datasets/YuchengZhang/mooncake-trace/resolve/main/mooncake_trace.jsonl"
)
QWEN_URLS=(
  "https://raw.githubusercontent.com/ai-dynamo/aiperf/main/examples/traces/qwen_coder_blksz_16.jsonl"
  "https://huggingface.co/datasets/Alibaba-NLP/bailian-trace/resolve/main/qwen_coder_blksz_16.jsonl"
)

download_first() {
  local dest="$1"
  shift
  local url
  mkdir -p "$(dirname "${dest}")"
  if [[ -f "${dest}" && -s "${dest}" ]]; then
    echo "[fetch] already present: ${dest}"
    return 0
  fi
  for url in "$@"; do
    echo "[fetch] try ${url}"
    if curl -fL --retry 2 --connect-timeout 15 -o "${dest}.partial" "${url}"; then
      mv "${dest}.partial" "${dest}"
      echo "[fetch] saved ${dest}"
      return 0
    fi
    rm -f "${dest}.partial"
  done
  echo "[error] failed to download $(basename "${dest}")" >&2
  return 1
}

main() {
  local which="${1:-all}"
  case "${which}" in
    mooncake|chat)
      download_first "${MOONCAKE_PATH}" "${MOONCAKE_URLS[@]}"
      ;;
    qwen|agentic|bailian)
      download_first "${QWEN_PATH}" "${QWEN_URLS[@]}"
      ;;
    all)
      download_first "${MOONCAKE_PATH}" "${MOONCAKE_URLS[@]}"
      download_first "${QWEN_PATH}" "${QWEN_URLS[@]}"
      ;;
    *)
      echo "usage: $0 [all|mooncake|qwen]" >&2
      exit 2
      ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
