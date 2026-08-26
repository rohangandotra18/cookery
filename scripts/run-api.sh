#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${FIREWORKS_API_KEY:-}" || -z "${LANGSMITH_API_KEY:-}${LANGCHAIN_API_KEY:-}" ]]; then
  # Keys live in the shell, never in the iOS app.
  source "$HOME/.zshrc" >/dev/null 2>&1 || true
fi
export PYTHONUNBUFFERED=1
exec python3 server/pantry_api.py
