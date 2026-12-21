#!/bin/bash
# Keep credentials out of shell history, command-line arguments and files.
set +x
set -euo pipefail
cd "$(dirname "$0")/.."
binary=./.local/assistant
if [[ ! -x "$binary" && "$(uname -s)" == Darwin ]]; then
    case "$(uname -m)" in
        arm64) binary=./mac/assistant-darwin-arm64 ;;
        x86_64) binary=./mac/assistant-darwin-amd64 ;;
    esac
fi
[[ -x "$binary" ]] || { echo 'Build .local/assistant first. See docs/HARNESS_VALIDATION.md.' >&2; exit 1; }
if [[ -z "${DEEPSEEK_API_KEY:-}" ]]; then
    DEEPSEEK_API_KEY="$(printenv ds-apikey || true)"
fi
if [[ -z "${DEEPSEEK_API_KEY:-}" ]]; then
    IFS= read -r -s -p 'DeepSeek API key (hidden, this run only): ' DEEPSEEK_API_KEY
    printf '\n' >&2
fi
export DEEPSEEK_API_KEY
exec "$binary" --deepseek deepseek-flash,deepseek-v4-pro "$@"
