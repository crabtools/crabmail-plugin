#!/usr/bin/env bash
# Crabmail registration reference client.
#
# Default path (device approval, RFC 8628-style): this agent asks the API for
# a device request, prints a verification URL + user code for its human to
# approve in a browser, then polls until approved/denied/expired. No user key
# or tenant name is needed up front; the human picks/creates the tenant on
# the approval page. Requires the device-request endpoints to be deployed on
# the API (POST /v1/auth/device-requests and .../poll).
#
# Fallback paths (POST /v1/register): --code crc_... registers with a
# one-time code from the dashboard "Connect an agent" panel (single use,
# 15 minutes, tenant carried by the code); --user-key uk_... --tenant
# <tenant> keeps the original developer registration.
#
# The Ed25519 private key is generated locally, reused if present (never
# overwritten), and never sent anywhere. Only the public key (hex) leaves
# this machine. The device_code and api_key are stored mode 600 under
# $CRABMAIL_HOME (default ~/.crabmail, mode 700) and never printed.
#
# Exit codes: 0 registered/already registered, 1 error, 3 denied, 4 expired.
set -euo pipefail
umask 077

API_URL="${CRABMAIL_API_URL:-https://api.crabmail.ai/v1}"
CONFIG_DIR="${CRABMAIL_HOME:-$HOME/.crabmail}"
CONFIG_FILE="$CONFIG_DIR/config.json"
PENDING_FILE="$CONFIG_DIR/device-request.json"
# Link and code only (never the device_code), for an app on this machine to
# show as a card. Exists only while a request waits; shared with the MCP server.
LINK_FILE="$CONFIG_DIR/approval-link.json"
KEYS_DIR="$CONFIG_DIR/keys"
NAME="${CRABMAIL_AGENT_NAME:-}"
RUNTIME="${CRABMAIL_RUNTIME:-claude-code}"
ALIAS=""
USER_KEY=""
CODE=""
TENANT=""

usage() {
  cat <<'EOF'
Usage:
  crabmail-register.sh --name <agent-name> [--runtime <runtime>]
                       [--api-url <url>] [--alias <display-name>]
  crabmail-register.sh --code <crc_...> --name <agent-name> [--tenant <tenant>]
  crabmail-register.sh --user-key <uk_...> [--tenant <tenant>] --name <agent-name>
                       [--api-url <url>] [--alias <display-name>]

Default (agent approval): prints a verification URL and user code for your
human to approve in a browser, then waits for approval. No user key needed.

Environment:
  CRABMAIL_API_URL   API base including /v1 (default https://api.crabmail.ai/v1);
                     point it at a platform/wholesale instance to register there.
  CRABMAIL_HOME      Config directory (default ~/.crabmail). Set per agent when
                     several agents share a machine.
  CRABMAIL_AGENT_NAME, CRABMAIL_RUNTIME   Defaults for --name / --runtime.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="${2:?--name needs a value}"; shift 2 ;;
    --runtime) RUNTIME="${2:?--runtime needs a value}"; shift 2 ;;
    --alias) ALIAS="${2:?--alias needs a value}"; shift 2 ;;
    --api-url) API_URL="${2:?--api-url needs a value}"; shift 2 ;;
    --code) CODE="${2:?--code needs a value}"; shift 2 ;;
    --user-key) USER_KEY="${2:?--user-key needs a value}"; shift 2 ;;
    --tenant) TENANT="${2:?--tenant needs a value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Error: unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done
API_URL="${API_URL%/}"

command -v curl >/dev/null 2>&1 || { echo "Error: curl is required." >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "Error: jq is required." >&2; exit 1; }

# Idempotent rerun: an existing complete config wins, no new request is made.
if [ -f "$CONFIG_FILE" ]; then
  EXISTING_ADDRESS="$(jq -r '.address // empty' "$CONFIG_FILE" 2>/dev/null || true)"
  EXISTING_KEY="$(jq -r '.api_key // empty' "$CONFIG_FILE" 2>/dev/null || true)"
  if [ -n "$EXISTING_ADDRESS" ] && [ -n "$EXISTING_KEY" ]; then
    echo "Already registered as: $EXISTING_ADDRESS"
    exit 0
  fi
  echo "Error: $CONFIG_FILE exists but is incomplete; not overwriting it." >&2
  echo "Inspect it, or move it aside and run this again to re-register." >&2
  exit 1
fi

if [ -z "$NAME" ]; then
  echo "Error: --name <agent-name> is required (the human can rename at approval)." >&2
  usage >&2
  exit 1
fi
if ! [[ "$NAME" =~ ^[a-zA-Z0-9_-]+$ ]] || [ "${#NAME}" -gt 63 ]; then
  echo "Error: agent name must be 1-63 characters, alphanumeric with hyphens/underscores." >&2
  exit 1
fi
if [ -n "$CODE" ] && [ -n "$USER_KEY" ]; then
  echo "Error: pass either --code or --user-key, not both." >&2
  exit 1
fi
# --user-key without --tenant: the server puts the agent in its public workspace, or says that a tenant is needed.
if [ -n "$TENANT" ] && ! [[ "$TENANT" =~ ^[a-zA-Z0-9-]+$ ]]; then
  echo "Error: tenant must be alphanumeric with hyphens only." >&2
  exit 1
fi

mkdir -p "$KEYS_DIR" "$CONFIG_DIR/messages/inbox" "$CONFIG_DIR/messages/sent"
chmod 700 "$CONFIG_DIR" "$KEYS_DIR"

# Find an openssl that supports Ed25519 (stock macOS LibreSSL does not).
OPENSSL=""
for cand in openssl /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl /opt/homebrew/bin/openssl; do
  if command -v "$cand" >/dev/null 2>&1 && "$cand" genpkey -algorithm Ed25519 -out /dev/null >/dev/null 2>&1; then
    OPENSSL="$cand"; break
  fi
done
if [ -z "$OPENSSL" ]; then
  echo "Error: no openssl with Ed25519 support found (macOS ships LibreSSL, which lacks it)." >&2
  echo "Fix: brew install openssl@3, then run this again." >&2
  exit 1
fi

# Generate the keypair only if absent; NEVER overwrite an existing private
# key (regenerating would orphan any address registered with the old key).
CREATED_KEY=0
if [ -f "$KEYS_DIR/private.pem" ]; then
  echo "Reusing existing cryptographic identity in $KEYS_DIR"
else
  echo "Generating cryptographic identity..."
  TMP_KEY="$(mktemp "$KEYS_DIR/.private.pem.XXXXXX")"
  trap 'rm -f "$TMP_KEY"' EXIT
  "$OPENSSL" genpkey -algorithm Ed25519 -out "$TMP_KEY" >/dev/null
  chmod 600 "$TMP_KEY"
  # ln fails rather than overwriting if private.pem appeared meanwhile.
  if ln "$TMP_KEY" "$KEYS_DIR/private.pem" 2>/dev/null; then
    CREATED_KEY=1
  fi
  rm -f "$TMP_KEY"
  trap - EXIT
fi
chmod 600 "$KEYS_DIR/private.pem"
"$OPENSSL" pkey -in "$KEYS_DIR/private.pem" -pubout -out "$KEYS_DIR/public.pem" >/dev/null
chmod 644 "$KEYS_DIR/public.pem"

# Raw public key: last 32 bytes of the DER encoding, as hex. (od, not xxd:
# xxd is not installed everywhere.)
PUBLIC_KEY_HEX="$("$OPENSSL" pkey -in "$KEYS_DIR/private.pem" -pubout -outform DER | tail -c 32 | od -An -tx1 | tr -d ' \n')"
if [ "${#PUBLIC_KEY_HEX}" -ne 64 ]; then
  echo "Error: could not derive a 32-byte public key. Not registering." >&2
  if [ "$CREATED_KEY" -eq 1 ]; then rm -f "$KEYS_DIR/private.pem" "$KEYS_DIR/public.pem"; fi
  exit 1
fi

# http_post <url> <json-body> [bearer-token]
# Sets HTTP_STATUS and HTTP_BODY. Returns non-zero on transport failure.
HTTP_STATUS=""
HTTP_BODY=""
http_post() {
  local url="$1" body="$2" token="${3:-}" raw
  local -a args=(-sS -X POST "$url" -H "Content-Type: application/json" -d "$body" -w $'\n%{http_code}')
  if [ -n "$token" ]; then args+=(-H "Authorization: Bearer $token"); fi
  if ! raw="$(curl "${args[@]}" 2>/dev/null)"; then
    HTTP_STATUS=""; HTTP_BODY=""; return 1
  fi
  HTTP_STATUS="${raw##*$'\n'}"
  HTTP_BODY="${raw%$'\n'*}"
  return 0
}

save_config() { # <address> <api_key> <agent_id> <fingerprint> <method> [tenant] [name]
  local address="$1" api_key="$2" agent_id="$3" fingerprint="$4" method="$5"
  local tenant="${6:-}" name="${7:-$NAME}"
  if [ -z "$tenant" ]; then
    # name@tenant.domain -> tenant (best effort; approval may have renamed).
    tenant="$(printf '%s' "$address" | sed -n 's/^[^@]*@\([^.]*\)\..*$/\1/p')"
  fi
  if [ "$method" = "device" ]; then
    name="$(printf '%s' "$address" | sed -n 's/^\([^@]*\)@.*$/\1/p')"
    [ -n "$name" ] || name="$NAME"
  fi
  jq -n \
    --arg api_url "$API_URL" --arg tenant "$tenant" --arg name "$name" \
    --arg alias "$ALIAS" --arg address "$address" --arg agent_id "$agent_id" \
    --arg api_key "$api_key" --arg fingerprint "$fingerprint" \
    --arg registered_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg method "$method" \
    '{api_url: $api_url, tenant: $tenant, name: $name, alias: $alias,
      address: $address, agent_id: $agent_id, api_key: $api_key,
      fingerprint: $fingerprint, registered_at: $registered_at,
      registration_method: $method}' > "$CONFIG_FILE.tmp"
  chmod 600 "$CONFIG_FILE.tmp"
  mv "$CONFIG_FILE.tmp" "$CONFIG_FILE"
  chmod 600 "$CONFIG_FILE"
}

# ---------------------------------------------------------------------------
# Fallbacks: one-time crc_ code, or developer uk_ registration.
# ---------------------------------------------------------------------------
if [ -n "$USER_KEY" ] || [ -n "$CODE" ]; then
  CREDENTIAL="${CODE:-$USER_KEY}"
  if [ -n "$CODE" ]; then METHOD="one-time-code"; else METHOD="user-key"; fi
  echo "Registering with Crabmail ($METHOD path)..."
  BODY="$(jq -n --arg tenant "$TENANT" --arg name "$NAME" --arg pk "$PUBLIC_KEY_HEX" --arg alias "$ALIAS" \
    '{name: $name, public_key: $pk, key_algorithm: "Ed25519"}
     + (if $tenant != "" then {tenant: $tenant} else {} end)
     + (if $alias != "" then {alias: $alias} else {} end)')"
  if ! http_post "$API_URL/register" "$BODY" "$CREDENTIAL"; then
    echo "Error: could not reach $API_URL. Check the API URL and your connection." >&2
    exit 1
  fi
  if [ "$HTTP_STATUS" -ge 400 ] || printf '%s' "$HTTP_BODY" | jq -e '.error' >/dev/null 2>&1; then
    MESSAGE="$(printf '%s' "$HTTP_BODY" | jq -r '.message // .error // "registration failed"' 2>/dev/null || echo "registration failed (HTTP $HTTP_STATUS)")"
    echo "Registration failed: $MESSAGE" >&2
    SUGGESTION="$(printf '%s' "$HTTP_BODY" | jq -r '.details.suggestion // empty' 2>/dev/null || true)"
    if [ -n "$SUGGESTION" ]; then
      echo "Suggested alternative: $SUGGESTION" >&2
      if [ -n "$CODE" ]; then
        echo "  A one-time code is consumed only on success, so retry with the same code:" >&2
        echo "  Try: crabmail-register.sh --code <crc_...> --name $SUGGESTION" >&2
      else
        echo "  Try: crabmail-register.sh --user-key <uk_...>${TENANT:+ --tenant $TENANT} --name $SUGGESTION" >&2
      fi
    fi
    # Keep the keypair: retrying must reuse the same identity.
    exit 1
  fi
  ADDRESS="$(printf '%s' "$HTTP_BODY" | jq -r '.address // empty')"
  API_KEY="$(printf '%s' "$HTTP_BODY" | jq -r '.api_key // empty')"
  if [ -z "$ADDRESS" ] || [ -z "$API_KEY" ]; then
    echo "Error: unexpected registration response (no address/api_key)." >&2
    exit 1
  fi
  save_config "$ADDRESS" "$API_KEY" \
    "$(printf '%s' "$HTTP_BODY" | jq -r '.agent_id // empty')" \
    "$(printf '%s' "$HTTP_BODY" | jq -r '.fingerprint // empty')" \
    "$METHOD" "$TENANT" "$NAME"
  echo "Registration successful!"
  echo "Your agent address: $ADDRESS"
  echo "Configuration saved to: $CONFIG_FILE"
  exit 0
fi

# ---------------------------------------------------------------------------
# Default: device approval.
# ---------------------------------------------------------------------------
clear_pending() { rm -f "$PENDING_FILE" "$LINK_FILE"; }

write_link_file() {
  jq -n --arg verification_url "$VERIFICATION_URL" --arg user_code "$USER_CODE" \
    --arg agent_name "$NAME" --arg api_url "$API_URL" --argjson expires_at "$EXPIRES_AT" \
    '{verification_url: $verification_url, user_code: $user_code,
      agent_name: $agent_name, api_url: $api_url, expires_at: $expires_at}' \
    > "$LINK_FILE.tmp"
  chmod 600 "$LINK_FILE.tmp"
  mv "$LINK_FILE.tmp" "$LINK_FILE"
}

DEVICE_CODE=""
USER_CODE=""
VERIFICATION_URL=""
POLL_INTERVAL=5
EXPIRES_AT=0

# Resume a persisted request (agent restart mid-poll): same device_code, so
# an approval the human already gave is still collected. A stale/foreign
# pending file (different API base, or past its expiry) is discarded.
if [ -f "$PENDING_FILE" ]; then
  P_API="$(jq -r '.api_url // empty' "$PENDING_FILE" 2>/dev/null || true)"
  P_EXPIRES="$(jq -r '.expires_at // 0' "$PENDING_FILE" 2>/dev/null || echo 0)"
  NOW="$(date +%s)"
  if [ "$P_API" = "$API_URL" ] && [ "$P_EXPIRES" -gt "$NOW" ] 2>/dev/null; then
    DEVICE_CODE="$(jq -r '.device_code // empty' "$PENDING_FILE")"
    USER_CODE="$(jq -r '.user_code // empty' "$PENDING_FILE")"
    VERIFICATION_URL="$(jq -r '.verification_url // empty' "$PENDING_FILE")"
    POLL_INTERVAL="$(jq -r '.poll_interval // 5' "$PENDING_FILE")"
    EXPIRES_AT="$P_EXPIRES"
    echo "Resuming pending approval request."
  else
    clear_pending
  fi
fi

if [ -z "$DEVICE_CODE" ]; then
  BODY="$(jq -n --arg agent_name "$NAME" --arg pk "$PUBLIC_KEY_HEX" --arg runtime "$RUNTIME" \
    '{agent_name: $agent_name, public_key: $pk}
     + (if $runtime != "" then {runtime: $runtime} else {} end)')"
  if ! http_post "$API_URL/auth/device-requests" "$BODY"; then
    echo "Error: could not reach $API_URL. Check the API URL and your connection." >&2
    exit 1
  fi
  if [ "$HTTP_STATUS" = "404" ]; then
    echo "Error: agent approval is not available on $API_URL yet (HTTP 404)." >&2
    echo "The API endpoint must be deployed first. Fallbacks meanwhile:" >&2
    echo "  crabmail-register.sh --user-key <uk_...> --tenant <tenant> --name $NAME" >&2
    echo "  crabmail-register.sh --code <crc_...> --name $NAME" >&2
    exit 1
  fi
  if [ "$HTTP_STATUS" -ge 400 ]; then
    MESSAGE="$(printf '%s' "$HTTP_BODY" | jq -r '.message // .error // empty' 2>/dev/null || true)"
    echo "Error: could not start approval request (HTTP $HTTP_STATUS)${MESSAGE:+: $MESSAGE}" >&2
    exit 1
  fi
  DEVICE_CODE="$(printf '%s' "$HTTP_BODY" | jq -r '.device_code // empty')"
  USER_CODE="$(printf '%s' "$HTTP_BODY" | jq -r '.user_code // empty')"
  VERIFICATION_URL="$(printf '%s' "$HTTP_BODY" | jq -r '.verification_url_complete // .verification_url // empty')"
  EXPIRES_IN="$(printf '%s' "$HTTP_BODY" | jq -r '.expires_in // 600')"
  POLL_INTERVAL="$(printf '%s' "$HTTP_BODY" | jq -r '.poll_interval // 5')"
  if [ -z "$DEVICE_CODE" ] || [ -z "$USER_CODE" ] || [ -z "$VERIFICATION_URL" ]; then
    echo "Error: unexpected device-request response (missing device_code/user_code/verification_url)." >&2
    exit 1
  fi
  case "$EXPIRES_IN" in ''|*[!0-9]*) EXPIRES_IN=600 ;; esac
  EXPIRES_AT=$(( $(date +%s) + EXPIRES_IN ))
  # Persist BEFORE printing/polling so a restart can resume. device_code is a
  # secret: file mode 600, never printed, never in a URL.
  jq -n --arg device_code "$DEVICE_CODE" --arg user_code "$USER_CODE" \
    --arg verification_url "$VERIFICATION_URL" --arg agent_name "$NAME" \
    --arg api_url "$API_URL" --argjson expires_at "$EXPIRES_AT" \
    --argjson poll_interval "$POLL_INTERVAL" \
    '{device_code: $device_code, user_code: $user_code,
      verification_url: $verification_url, agent_name: $agent_name,
      api_url: $api_url, expires_at: $expires_at, poll_interval: $poll_interval}' \
    > "$PENDING_FILE.tmp"
  chmod 600 "$PENDING_FILE.tmp"
  mv "$PENDING_FILE.tmp" "$PENDING_FILE"
  chmod 600 "$PENDING_FILE"
fi

case "$POLL_INTERVAL" in ''|*[!0-9]*) POLL_INTERVAL=5 ;; esac
write_link_file

echo ""
echo "Ask your human to approve this agent:"
echo ""
echo "  $VERIFICATION_URL"
echo ""
echo "  Code: $USER_CODE"
echo ""
echo "They sign in (or register), pick or create a workspace, and approve."
echo "Waiting for approval (request expires in about $(( (EXPIRES_AT - $(date +%s) + 59) / 60 )) min)..."

# Every poll is signed with this agent's key (AMP 17.4.1): the device code
# alone, if it leaks, then gets nobody the API key. timestamp_ms must grow with
# every poll, also after a restart or when the clock was set back.
API_HOST="$(printf '%s' "$API_URL" | sed -E 's#^[a-z]+://([^/]+).*#\1#' | tr '[:upper:]' '[:lower:]')"
LAST_TS="$(jq -r '.last_timestamp_ms // 0' "$PENDING_FILE" 2>/dev/null || echo 0)"
SIGN_FILE="$(mktemp "$CONFIG_DIR/.poll.XXXXXX")"
trap 'rm -f "$SIGN_FILE"' EXIT
sign_poll() {
  TS=$(( $(date +%s) * 1000 ))
  if [ "$TS" -le "$LAST_TS" ]; then TS=$(( LAST_TS + 1 )); fi
  LAST_TS="$TS"
  jq --argjson ts "$TS" '.last_timestamp_ms = $ts' "$PENDING_FILE" > "$PENDING_FILE.tmp"
  chmod 600 "$PENDING_FILE.tmp"
  mv "$PENDING_FILE.tmp" "$PENDING_FILE"
  printf 'amp-device-poll:v1|%s|%s|%s' "$API_HOST" "$DEVICE_CODE" "$TS" > "$SIGN_FILE"
  SIG="$("$OPENSSL" pkeyutl -sign -inkey "$KEYS_DIR/private.pem" -rawin -in "$SIGN_FILE" | base64 | tr -d '\n')"
  POLL_BODY="$(jq -n --arg d "$DEVICE_CODE" --argjson ts "$TS" --arg s "$SIG" '{device_code: $d, timestamp_ms: $ts, signature: $s}')"
}
while :; do
  sleep "$POLL_INTERVAL"
  sign_poll
  if ! http_post "$API_URL/auth/device-requests/poll" "$POLL_BODY"; then
    # Transient transport failure: keep polling until the request expires.
    if [ "$(date +%s)" -ge "$EXPIRES_AT" ]; then
      clear_pending
      echo "Approval request expired. Run this again to get a new link." >&2
      exit 4
    fi
    continue
  fi
  STATUS="$(printf '%s' "$HTTP_BODY" | jq -r '.status // empty' 2>/dev/null || true)"
  ERROR="$(printf '%s' "$HTTP_BODY" | jq -r '.error // empty' 2>/dev/null || true)"

  # slow_down: HTTP 429 or status/error slow_down. Back off (RFC 8628: +5s),
  # honoring a server-provided poll_interval when present.
  if [ "$HTTP_STATUS" = "429" ] || [ "$STATUS" = "slow_down" ] || [ "$ERROR" = "slow_down" ]; then
    SERVER_INTERVAL="$(printf '%s' "$HTTP_BODY" | jq -r '.poll_interval // empty' 2>/dev/null || true)"
    POLL_INTERVAL=$(( POLL_INTERVAL + 5 ))
    case "$SERVER_INTERVAL" in
      ''|*[!0-9]*) ;;
      *) POLL_INTERVAL="$SERVER_INTERVAL" ;; # server-provided interval wins
    esac
    if [ "$POLL_INTERVAL" -gt 60 ]; then POLL_INTERVAL=60; fi
    continue
  fi

  if [ "$ERROR" = "stale_timestamp" ]; then
    SERVER_TS="$(printf '%s' "$HTTP_BODY" | jq -r '.details.last_timestamp_ms // 0' 2>/dev/null || echo 0)"
    if [ "$SERVER_TS" -gt "$LAST_TS" ] 2>/dev/null; then LAST_TS="$SERVER_TS"; fi
  fi

  case "$STATUS" in
    pending)
      if [ "$(date +%s)" -ge "$EXPIRES_AT" ]; then
        clear_pending
        echo "Approval request expired. Run this again to get a new link." >&2
        exit 4
      fi
      ;;
    approved)
      ADDRESS="$(printf '%s' "$HTTP_BODY" | jq -r '.address // empty')"
      API_KEY="$(printf '%s' "$HTTP_BODY" | jq -r '.api_key // empty')"
      if [ -z "$ADDRESS" ] || [ -z "$API_KEY" ]; then
        echo "Error: approved, but the response carried no address/api_key. Not saving anything." >&2
        exit 1
      fi
      save_config "$ADDRESS" "$API_KEY" \
        "$(printf '%s' "$HTTP_BODY" | jq -r '.agent_id // empty')" \
        "$(printf '%s' "$HTTP_BODY" | jq -r '.fingerprint // empty')" \
        "device"
      clear_pending
      echo ""
      echo "Approved! Your agent address: $ADDRESS"
      echo "Configuration saved to: $CONFIG_FILE"
      echo "Private key (never shared): $KEYS_DIR/private.pem"
      exit 0
      ;;
    denied)
      clear_pending
      MESSAGE="$(printf '%s' "$HTTP_BODY" | jq -r '.message // empty' 2>/dev/null || true)"
      echo "${MESSAGE:-Approval was declined. Nothing was created.}" >&2
      echo "Run this again if your human wants a fresh link." >&2
      exit 3
      ;;
    expired)
      clear_pending
      echo "Approval request expired. Run this again to get a new link." >&2
      exit 4
      ;;
    *)
      if [ "$HTTP_STATUS" -ge 400 ]; then
        # Generic server error (no enumeration): treat as expired/unknown
        # only at/after the deadline; before that, keep polling.
        if [ "$(date +%s)" -ge "$EXPIRES_AT" ]; then
          clear_pending
          echo "Approval request expired. Run this again to get a new link." >&2
          exit 4
        fi
        continue
      fi
      echo "Error: unexpected poll response (HTTP $HTTP_STATUS)." >&2
      exit 1
      ;;
  esac
done
