#!/bin/sh
# Start the virtual-gaffer server with the gateway key fetched at start-up.
# The key lives only in this process's environment: it is never written to disk,
# never passed in argv and never logged.
set -eu

# An executable that prints the model gateway's API key on stdout (set by install.sh).
KEY_HELPER="${GAFFER_KEY_HELPER:?set GAFFER_KEY_HELPER to a program that prints the model API key}"
NODE="${GAFFER_NODE:-/usr/local/bin/node}"
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"

if [ ! -x "$KEY_HELPER" ]; then
  echo "run.sh: key helper $KEY_HELPER is missing or not executable" >&2
  exit 1
fi
GAFFER_LLM_API_KEY="$("$KEY_HELPER")"
if [ -z "$GAFFER_LLM_API_KEY" ]; then
  echo "run.sh: key helper returned an empty key" >&2
  exit 1
fi
export GAFFER_LLM_API_KEY

exec "$NODE" "$APP_DIR/src/main.ts"
