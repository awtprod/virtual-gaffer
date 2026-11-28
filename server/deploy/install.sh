#!/bin/sh
# Install (or update) and restart the virtual-gaffer system unit, then publish it on the
# tailnet with `tailscale serve` on :8451. Run as root (or via sudo) on the server:
#
#   sudo GAFFER_OWNER_LOGINS=you@example.com GAFFER_KEY_HELPER=/path/to/print-api-key server/deploy/install.sh
#
# Settings (environment, or server/deploy/local.env, which is not in the repository; see local.env.example):
#   GAFFER_OWNER_LOGINS   comma-separated Tailscale logins allowed to use the API (required)
#   GAFFER_KEY_HELPER     program that prints the model gateway's API key (required)
#   GAFFER_SERVICE_USER   user the service runs as (default: gaffer; must exist)
#   GAFFER_DATA_DIR       where sessions and media are kept (default: /var/lib/virtual-gaffer)
#   GAFFER_LLM_BASE_URL   Anthropic-compatible Messages API base URL (default: http://127.0.0.1:8317)
#
# Idempotent: re-running updates the unit file and restarts only this service.
set -eu

UNIT=virtual-gaffer.service
APP_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Values already in the environment win over local.env (it uses `: "${NAME:=value}"` lines).
if [ -f "$APP_DIR/deploy/local.env" ]; then
  . "$APP_DIR/deploy/local.env"
fi
OWNER_LOGINS="${GAFFER_OWNER_LOGINS:-}"
KEY_HELPER="${GAFFER_KEY_HELPER:-}"
SERVICE_USER="${GAFFER_SERVICE_USER:-gaffer}"
DATA_DIR="${GAFFER_DATA_DIR:-/var/lib/virtual-gaffer}"
LLM_BASE_URL="${GAFFER_LLM_BASE_URL:-http://127.0.0.1:8317}"

if [ "$(id -u)" -ne 0 ]; then
  echo "install.sh: run as root" >&2
  exit 1
fi
if [ -z "$OWNER_LOGINS" ]; then
  echo "install.sh: set GAFFER_OWNER_LOGINS (comma-separated Tailscale logins allowed to use the API)" >&2
  exit 1
fi
case "$OWNER_LOGINS" in
  *[!A-Za-z0-9@._+,-]*)
    echo "install.sh: GAFFER_OWNER_LOGINS contains unexpected characters" >&2
    exit 1
    ;;
esac
if [ -z "$KEY_HELPER" ] || [ ! -x "$KEY_HELPER" ]; then
  echo "install.sh: set GAFFER_KEY_HELPER to an executable that prints the model API key" >&2
  exit 1
fi
if ! id "$SERVICE_USER" >/dev/null 2>&1; then
  echo "install.sh: user $SERVICE_USER does not exist (set GAFFER_SERVICE_USER)" >&2
  exit 1
fi
SERVICE_GROUP="$(id -gn "$SERVICE_USER")"
for v in "$KEY_HELPER" "$SERVICE_USER" "$SERVICE_GROUP" "$DATA_DIR" "$LLM_BASE_URL"; do
  case "$v" in
    *[!A-Za-z0-9@._+:/-]*)
      echo "install.sh: a setting contains unexpected characters: $v" >&2
      exit 1
      ;;
  esac
done

chmod 0755 "$APP_DIR/deploy/run.sh"
# Root may run with umask 077, so set the parent's mode explicitly or the service user cannot reach the data dir.
install -d -o root -g root -m 0755 "$(dirname "$DATA_DIR")"
chmod 0755 "$(dirname "$DATA_DIR")"
install -d -o "$SERVICE_USER" -g "$SERVICE_GROUP" -m 0750 "$DATA_DIR"

tmp_unit="$(mktemp)"
trap 'rm -f "$tmp_unit"' EXIT
sed -e "s#@APP_DIR@#$APP_DIR#g" -e "s#@OWNER_LOGINS@#$OWNER_LOGINS#g" \
    -e "s#@SERVICE_USER@#$SERVICE_USER#g" -e "s#@SERVICE_GROUP@#$SERVICE_GROUP#g" \
    -e "s#@DATA_DIR@#$DATA_DIR#g" -e "s#@LLM_BASE_URL@#$LLM_BASE_URL#g" -e "s#@KEY_HELPER@#$KEY_HELPER#g" \
    "$APP_DIR/deploy/$UNIT" >"$tmp_unit"
install -o root -g root -m 0644 "$tmp_unit" "/etc/systemd/system/$UNIT"

systemctl daemon-reload
systemctl enable "$UNIT"
systemctl restart "$UNIT"

# Wait for the health endpoint (up to ~15 s) before publishing it.
i=0
until curl -fsS http://127.0.0.1:4196/health >/dev/null 2>&1; do
  i=$((i + 1))
  if [ "$i" -ge 30 ]; then
    echo "install.sh: service did not become healthy; see: journalctl -u $UNIT -n 50" >&2
    exit 1
  fi
  sleep 0.5
done

tailscale serve --bg --https=8451 http://127.0.0.1:4196
echo "virtual-gaffer is up: $(curl -fsS http://127.0.0.1:4196/health)"
tailscale serve status
