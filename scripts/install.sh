#!/usr/bin/env bash
# AnyGravity installer: route Google Antigravity through any OpenAI-compatible provider.
# macOS only. Quit Antigravity before running this script.
#
# Usage:
#   bash scripts/install.sh [--base-url URL] [--model MODEL] [--reconfigure]
#
# What it does:
#   1. Saves provider settings (base URL, model) and optional API key in ~/.anygravity.
#   2. Generates a local root CA + TLS certificate for antigrav.localhost.localdomain.in.
#   3. Trusts the root CA in the System keychain (sudo).
#   4. Adds "127.0.0.1 antigrav.localhost.localdomain.in" to /etc/hosts (sudo).
#   5. Installs + starts the LaunchAgent (proxy on 127.0.0.1:443, auto-restart).
#   6. Backs up stock Antigravity.app, patches a copy (app.asar + language_server),
#      ad-hoc re-signs it and puts the patched copy in /Applications (sudo).
#
# First run (interactive) prompts for base URL, model and API key. Re-running without
# --base-url/--model/--reconfigure reuses the saved provider config and key.
#
# Environment variables:
#   PROVIDER_BASE_URL             provider base URL or full /chat/completions URL
#   PROVIDER_MODEL                provider model id
#   PROVIDER_API_KEY              provider API key (optional; blank = no auth)
#   PROVIDER_SEND_REASONING_EFFORT  1/0 (default: 1)
#   PROVIDER_SEND_SIGNATURES        1/0 (default: 1)
#   PROXY_DIR                     default ~/.anygravity
#   SOURCE_APP                    stock Antigravity.app (default /Applications/Antigravity.app)
#   APP_PATH                      app to replace (default /Applications/Antigravity.app)
#   BACKUP_APP                    stock backup (default ~/antigravity_original.app)
#   PATCHED_APP                   patched copy (default ~/antigravity_patched/Antigravity.app)
#   NO_APP=1                      skip app patching/swapping (proxy + certs only)
#   SKIP_APP_SWAP=1               patch the copy but do not replace APP_PATH
set -euo pipefail

HOST="antigrav.localhost.localdomain.in"
LABEL="local.anygravity"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PROXY_DIR="${PROXY_DIR:-$HOME/.anygravity}"
SOURCE_APP="${SOURCE_APP:-/Applications/Antigravity.app}"
APP_PATH="${APP_PATH:-/Applications/Antigravity.app}"
BACKUP_APP="${BACKUP_APP:-$HOME/antigravity_original.app}"
PATCHED_APP="${PATCHED_APP:-$HOME/antigravity_patched/Antigravity.app}"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
CONFIG_FILE="$PROXY_DIR/config.env"
DOMAIN="gui/$(id -u)"

BASE_URL_ARG=""
MODEL_ARG=""
RECONFIGURE=0

info() { printf '\n== %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
AnyGravity installer (macOS)

Usage:
  bash scripts/install.sh [--base-url URL] [--model MODEL] [--reconfigure]

Options:
  --base-url URL   Provider base URL (e.g. https://zenmux.ai/api/v1) or a full
                   .../chat/completions endpoint. Environment: PROVIDER_BASE_URL.
  --model MODEL    Provider model id. Environment: PROVIDER_MODEL.
  --reconfigure    Ignore saved provider config/key and prompt (or use env) again.
  -h, --help       Show this help.

Environment:
  PROVIDER_API_KEY              Provider API key; if unset/blank and stdin is a TTY,
                                you are prompted (leave blank if not required).
  PROVIDER_SEND_REASONING_EFFORT  1/0 (default: 1)
  PROVIDER_SEND_SIGNATURES        1/0 (default: 1)
  PROXY_DIR                     Default ~/.anygravity
  NO_APP=1                      Skip patching/swapping Antigravity.app.
  SKIP_APP_SWAP=1               Build patched app but leave /Applications untouched.
  SOURCE_APP, APP_PATH, BACKUP_APP, PATCHED_APP  Override app paths.
EOF
}

normalize_url() {
  local u="$1"
  while [ "${u%/}" != "$u" ]; do u="${u%/}"; done
  if [ -z "$u" ]; then
    return 0
  fi
  case "$u" in
    */chat/completions) printf '%s' "$u" ;;
    *) printf '%s/chat/completions' "$u" ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --base-url)
      [ $# -ge 2 ] || fail "--base-url requires a value."
      BASE_URL_ARG="$2"; shift 2 ;;
    --base-url=*)
      BASE_URL_ARG="${1#*=}"; shift ;;
    --model)
      [ $# -ge 2 ] || fail "--model requires a value."
      MODEL_ARG="$2"; shift 2 ;;
    --model=*)
      MODEL_ARG="${1#*=}"; shift ;;
    --reconfigure)
      RECONFIGURE=1; shift ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      fail "Unknown argument: $1 (try --help)." ;;
  esac
done

# ---------------------------------------------------------------------------
info "Checking prerequisites"
# ---------------------------------------------------------------------------
[ "$(uname -s)" = "Darwin" ] || fail "This installer only supports macOS."
command -v python3 >/dev/null 2>&1 || fail "python3 not found (install Xcode Command Line Tools: xcode-select --install)."
command -v openssl >/dev/null 2>&1 || fail "openssl not found."
command -v curl >/dev/null 2>&1 || fail "curl not found."
if pgrep -x Antigravity >/dev/null 2>&1; then
  echo "Antigravity is running. Quit it before continuing so the app can be replaced safely."
  if [ -t 0 ]; then
    read -rp "Press Enter after quitting Antigravity (Ctrl-C to abort)... " _
  else
    fail "Quit Antigravity and re-run."
  fi
fi

# ---------------------------------------------------------------------------
info "Resolving provider settings"
# ---------------------------------------------------------------------------
CFG_BASE_URL=""
CFG_MODEL=""
CFG_SEND_REASONING_EFFORT=""
CFG_SEND_SIGNATURES=""
if [ "$RECONFIGURE" = "0" ] && [ -f "$CONFIG_FILE" ]; then
  # Generated by this installer; uses shell-quoted CFG_* values.
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
fi

BASE_URL="${BASE_URL_ARG:-${PROVIDER_BASE_URL:-${CFG_BASE_URL:-}}}"
MODEL="${MODEL_ARG:-${PROVIDER_MODEL:-${CFG_MODEL:-}}}"

if [ -z "$BASE_URL" ]; then
  if [ -t 0 ]; then
    while [ -z "$BASE_URL" ]; do
      read -rp "Provider base URL (e.g. https://zenmux.ai/api/v1 or http://127.0.0.1:11434/v1): " BASE_URL
    done
  else
    fail "No provider base URL. Pass --base-url URL or set PROVIDER_BASE_URL."
  fi
fi
if [ -z "$MODEL" ]; then
  if [ -t 0 ]; then
    while [ -z "$MODEL" ]; do
      read -rp "Provider model id (e.g. google/gemini-4-hydrogen or qwen3:8b): " MODEL
    done
  else
    fail "No provider model. Pass --model MODEL or set PROVIDER_MODEL."
  fi
fi
BASE_URL="$(normalize_url "$BASE_URL")"
MODEL="$(printf '%s' "$MODEL" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
[ -n "$BASE_URL" ] || fail "Provider base URL is empty."
[ -n "$MODEL" ] || fail "Provider model is empty."

# Resolve the API key. Reuse the saved key when the provider base URL is unchanged
# and the user did not ask to reconfigure; otherwise use env or prompt.
KEY="${PROVIDER_API_KEY:-}"
EXISTING_KEY=""
if [ -s "$PROXY_DIR/key.txt" ]; then
  EXISTING_KEY="$(tr -d '[:space:]' < "$PROXY_DIR/key.txt")"
fi
KEY_ALREADY_RESOLVED=0
if [ "$RECONFIGURE" = "0" ] && [ -n "$CFG_BASE_URL" ] && [ "$BASE_URL" = "$CFG_BASE_URL" ]; then
  if [ -z "$KEY" ]; then
    KEY="$EXISTING_KEY"
  fi
  KEY_ALREADY_RESOLVED=1
fi
unset EXISTING_KEY
if [ "$KEY_ALREADY_RESOLVED" = "0" ] && [ -z "$KEY" ] && [ -t 0 ]; then
  read -rsp "Provider API key (leave blank if your provider does not need one): " KEY
  echo
fi
unset KEY_ALREADY_RESOLVED PROVIDER_API_KEY

SEND_REASONING_EFFORT="${PROVIDER_SEND_REASONING_EFFORT:-${CFG_SEND_REASONING_EFFORT:-1}}"
SEND_SIGNATURES="${PROVIDER_SEND_SIGNATURES:-${CFG_SEND_SIGNATURES:-1}}"
case "$SEND_REASONING_EFFORT" in 0|1) ;; *) fail "PROVIDER_SEND_REASONING_EFFORT must be 0 or 1." ;; esac
case "$SEND_SIGNATURES" in 0|1) ;; *) fail "PROVIDER_SEND_SIGNATURES must be 0 or 1." ;; esac

# ---------------------------------------------------------------------------
info "Configuring proxy directory: $PROXY_DIR"
# ---------------------------------------------------------------------------
umask 077
mkdir -p "$PROXY_DIR"
chmod 700 "$PROXY_DIR"
printf '%s' "$KEY" > "$PROXY_DIR/key.txt"
chmod 600 "$PROXY_DIR/key.txt"
unset KEY
{
  printf 'CFG_BASE_URL=%q\n' "$BASE_URL"
  printf 'CFG_MODEL=%q\n' "$MODEL"
  printf 'CFG_SEND_REASONING_EFFORT=%q\n' "$SEND_REASONING_EFFORT"
  printf 'CFG_SEND_SIGNATURES=%q\n' "$SEND_SIGNATURES"
} > "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"
if [ -s "$PROXY_DIR/key.txt" ]; then
  KEY_STATE="provided"
else
  KEY_STATE="none (unauthenticated)"
fi
echo "Provider: $BASE_URL"
echo "Model:    $MODEL"
echo "API key:  $KEY_STATE"

cp "$REPO_DIR/proxy/proxy.py" "$PROXY_DIR/proxy.py"
chmod 755 "$PROXY_DIR/proxy.py"
umask 022

# ---------------------------------------------------------------------------
info "TLS certificates (root CA + server leaf, <=825 days)"
# ---------------------------------------------------------------------------
PROXY_DIR="$PROXY_DIR" bash "$REPO_DIR/scripts/make_certs.sh"

# ---------------------------------------------------------------------------
info "Trusting the root CA in the System keychain (sudo required)"
# ---------------------------------------------------------------------------
if security verify-cert -c "$PROXY_DIR/server.pem" -p ssl -s "$HOST" >/dev/null 2>&1; then
  echo "Certificate is already trusted."
else
  sudo security add-trusted-cert -d -r trustRoot \
    -k /Library/Keychains/System.keychain "$PROXY_DIR/ca.pem"
  security verify-cert -c "$PROXY_DIR/server.pem" -p ssl -s "$HOST" >/dev/null 2>&1 \
    || fail "Root CA was added but the certificate still does not verify."
  echo "Root CA trusted."
fi

# ---------------------------------------------------------------------------
info "Adding hosts entry (sudo required)"
# ---------------------------------------------------------------------------
if grep -qE "^[[:space:]]*127\.0\.0\.1[[:space:]]+antigrav\.localhost\.localdomain\.in([[:space:]]|$)" /etc/hosts; then
  echo "127.0.0.1 $HOST is already in /etc/hosts."
elif grep -qE "^[[:space:]]*[^#]*[[:space:]]antigrav\.localhost\.localdomain\.in([[:space:]]|$)" /etc/hosts; then
  fail "$HOST already has a different /etc/hosts entry; remove it and re-run."
else
  printf '\n127.0.0.1 %s\n' "$HOST" | sudo tee -a /etc/hosts >/dev/null
  echo "Added 127.0.0.1 $HOST."
fi

# ---------------------------------------------------------------------------
info "Installing LaunchAgent: $PLIST"
# ---------------------------------------------------------------------------
mkdir -p "$(dirname "$PLIST")"
python3 - "$REPO_DIR/scripts/local.anygravity.plist.template" "$PLIST" \
  "$PROXY_DIR" "$BASE_URL" "$MODEL" "$SEND_REASONING_EFFORT" "$SEND_SIGNATURES" <<'PY'
import pathlib
import sys
import xml.sax.saxutils

tpl_path, out_path, proxy_dir, base_url, model, send_effort, send_sigs = sys.argv[1:8]
tpl = pathlib.Path(tpl_path).read_text(encoding="utf-8")
for placeholder, value in (
    ("__PROXY_DIR__", proxy_dir),
    ("__PROVIDER_BASE_URL__", base_url),
    ("__PROVIDER_MODEL__", model),
    ("__SEND_REASONING_EFFORT__", send_effort),
    ("__SEND_SIGNATURES__", send_sigs),
):
    tpl = tpl.replace(placeholder, xml.sax.saxutils.escape(value))
pathlib.Path(out_path).write_text(tpl, encoding="utf-8")
PY
plutil -lint "$PLIST" >/dev/null

# Stop any previous instance of this agent, then make sure port 443 is free.
launchctl bootout "$DOMAIN/$LABEL" >/dev/null 2>&1 || true
for _ in $(seq 1 20); do
  lsof -nP -iTCP:443 -sTCP:LISTEN >/dev/null 2>&1 || break
  sleep 0.25
done
if lsof -nP -iTCP:443 -sTCP:LISTEN >/dev/null 2>&1; then
  echo "Port 443 is already in use by another process:" >&2
  lsof -nP -iTCP:443 -sTCP:LISTEN >&2
  fail "Stop that process and re-run. Nothing was changed in /Applications."
fi

launchctl bootstrap "$DOMAIN" "$PLIST"
for _ in $(seq 1 20); do
  launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -q "state = running" && break
  sleep 0.25
done
if ! launchctl print "$DOMAIN/$LABEL" 2>/dev/null | grep -q "state = running"; then
  echo "--- $PROXY_DIR/proxy.err.log ---" >&2
  tail -20 "$PROXY_DIR/proxy.err.log" >&2 || true
  fail "Proxy failed to start."
fi

info "Verifying local HTTPS proxy"
code="$(curl -sS --noproxy '*' --cacert "$PROXY_DIR/ca.pem" \
  --resolve "$HOST:443:127.0.0.1" -o /dev/null -w '%{http_code}' \
  "https://$HOST/" 2>/dev/null || true)"
[ "$code" = "200" ] || fail "Local HTTPS check failed (expected 200, got '$code'). Check $PROXY_DIR/proxy.err.log."
echo "Proxy is up on :443 (TLS verified)."

# ---------------------------------------------------------------------------
if [ "${NO_APP:-0}" = "1" ]; then
  info "NO_APP=1: skipping Antigravity app patch"
else
  info "Patching an Antigravity copy (stock backup + patched build)"
  [ -d "$SOURCE_APP" ] || fail "No Antigravity app at $SOURCE_APP. Install it first, or pass SOURCE_APP=/path/to/stock/Antigravity.app."
  python3 "$REPO_DIR/scripts/patch_app.py" \
    --source "$SOURCE_APP" --backup "$BACKUP_APP" --patched "$PATCHED_APP"

  if [ "${SKIP_APP_SWAP:-0}" = "1" ]; then
    info "SKIP_APP_SWAP=1: patched app left at $PATCHED_APP (not copied to $APP_PATH)"
  else
    info "Installing patched app to $APP_PATH (sudo required)"
    osascript -e 'tell application "Antigravity" to quit' >/dev/null 2>&1 || true
    sleep 1
    sudo rm -rf "$APP_PATH"
    sudo ditto "$PATCHED_APP" "$APP_PATH"
    sudo xattr -cr "$APP_PATH"
    codesign --verify --verbose=2 "$APP_PATH" 2>&1 | tail -1
  fi
fi

cat <<EOF

Done.

  Provider:     $BASE_URL
  Model:        $MODEL
  API key:      $([ -s "$PROXY_DIR/key.txt" ] && echo "stored in $PROXY_DIR/key.txt (chmod 600)" || echo "not set (no Authorization header)")
  Proxy:        launchd agent "$LABEL" on https://$HOST:443
  Logs:         tail -f "$PROXY_DIR/proxy.err.log"
  Stock backup: $BACKUP_APP
  Patched app:  $PATCHED_APP

Next steps:
  1. Open Antigravity.
  2. Settings -> Models -> enable "Using your Gemini API key" (BYOK).
     - If your provider needs a key, paste the same provider API key.
     - If your provider is local/unauthenticated, enter any non-empty placeholder
       (the proxy uses $PROXY_DIR/key.txt and ignores the app-supplied key).
  3. Start a chat and check the log: tail -f "$PROXY_DIR/proxy.err.log"

To change provider/model later:
  bash scripts/install.sh --reconfigure

To return to stock Antigravity (Google account, free 5-hour quota mode):
  bash scripts/revert.sh
EOF
