#!/usr/bin/env bash
# Smoke test for scripts/crabmail-register.sh against a mock API implementing
# the device-approval contract shapes:
#   POST /v1/auth/device-requests        -> 201 {device_code,user_code,
#                                            verification_url,expires_in,poll_interval}
#   POST /v1/auth/device-requests/poll   -> {status: pending|approved|denied|
#                                            expired|slow_down, ...}
#   POST /v1/register                    -> uk_ fallback shape
# Scenarios: create->pending->slow_down->approved, denied, expired,
# resume-from-persisted-device_code, idempotent rerun, uk_ fallback,
# keypair reuse/never-overwrite, 700/600 permissions, private key never sent.
# No network beyond 127.0.0.1. Requires: bash, curl, jq, openssl, python3.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/crabmail-register.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"; [ -n "${MOCK_PID:-}" ] && kill "$MOCK_PID" 2>/dev/null' EXIT
FAILURES=0

pass() { echo "ok - $1"; }
fail() { echo "FAIL - $1"; FAILURES=$((FAILURES + 1)); }
check() { # <label> <condition...>
  local label="$1"; shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

cat > "$WORK/mock.py" <<'PY'
import base64, json, os, shutil, subprocess, sys, tempfile
from http.server import BaseHTTPRequestHandler, HTTPServer

SCENARIO = os.environ["MOCK_SCENARIO"]
LOG = os.environ["MOCK_LOG"]
state = {"polls": 0}

def log(entry):
    with open(LOG, "a") as f:
        f.write(json.dumps(entry) + "\n")

def signed(pk_hex, text, signature):
    """Verify an Ed25519 signature with openssl (python has none built in)."""
    d = tempfile.mkdtemp()
    names = [os.path.join(d, n) for n in ("pk", "msg", "sig")]
    for name, data in zip(names, (bytes.fromhex("302a300506032b6570032100" + pk_hex), text.encode(), base64.b64decode(signature))):
        with open(name, "wb") as f:
            f.write(data)
    return any(shutil.which(o) and subprocess.run([o, "pkeyutl", "-verify", "-pubin", "-keyform", "DER", "-inkey", names[0], "-rawin", "-in", names[1], "-sigfile", names[2]],
               capture_output=True).returncode == 0
               for o in ("openssl", "/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl"))

class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n).decode()
        try:
            body = json.loads(raw) if raw else {}
        except Exception:
            body = {"_unparsed": raw}
        log({"path": self.path, "body": body,
             "auth": self.headers.get("Authorization")})
        if self.path == "/v1/auth/device-requests":
            if SCENARIO == "notdeployed":
                return self.reply(404, {"error": "not_found"})
            assert body.get("agent_name"), "agent_name required"
            assert len(body.get("public_key", "")) == 64, "public_key hex"
            state["pk"] = body["public_key"]
            return self.reply(201, {
                "device_code": "dev_secret_123",
                "user_code": "ABCD-1234",
                "verification_url": "https://app.example.test/approve?code=ABCD-1234",
                "expires_in": 600, "poll_interval": 0})
        if self.path == "/v1/auth/device-requests/poll":
            assert body.get("device_code"), "device_code required"
            # Signed, for this host, and later than the poll before (AMP 17.4.1).
            assert body["timestamp_ms"] > state.get("ts", 0), "timestamp_ms must grow"
            state["ts"] = body["timestamp_ms"]
            if "pk" in state:
                assert signed(state["pk"], "amp-device-poll:v1|%s|%s|%d" % (self.headers["Host"].lower(), body["device_code"], body["timestamp_ms"]), body["signature"]), "signature"
            state["polls"] += 1
            p = state["polls"]
            if SCENARIO == "approved":
                if p == 1:
                    return self.reply(200, {"status": "pending"})
                if p == 2:
                    return self.reply(429, {"status": "slow_down", "poll_interval": 1})
                if p == 3:
                    return self.reply(200, {"status": "pending"})
                return self.reply(200, {"status": "approved",
                    "address": "lola@acme.example.test",
                    "api_key": "amp_test_sk_secret", "agent_id": "agt_1",
                    "fingerprint": "SHA256:test"})
            if SCENARIO == "denied":
                return self.reply(200, {"status": "denied"})
            if SCENARIO == "expired":
                return self.reply(200, {"status": "expired"})
            if SCENARIO == "resume":
                return self.reply(200, {"status": "approved",
                    "address": "lola@acme.example.test",
                    "api_key": "amp_test_sk_secret"})
            return self.reply(200, {"status": "pending"})
        if self.path == "/v1/register":
            auth = self.headers.get("Authorization") or ""
            assert auth.startswith("Bearer u") or auth.startswith("Bearer crc_")
            assert body.get("name") and body.get("public_key")
            if auth.startswith("Bearer u"): assert body.get("tenant")
            return self.reply(201, {"address": "lola@acme.example.test",
                "api_key": "amp_test_sk_secret", "agent_id": "agt_1",
                "fingerprint": "SHA256:test",
                "registered_at": "2026-12-14T00:00:00Z"})
        return self.reply(404, {"error": "not_found"})

srv = HTTPServer(("127.0.0.1", 0), H)
with open(os.environ["MOCK_PORT_FILE"], "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY

start_mock() { # <scenario>
  MOCK_SCENARIO="$1" MOCK_LOG="$WORK/log.jsonl" MOCK_PORT_FILE="$WORK/port" \
    python3 "$WORK/mock.py" &
  MOCK_PID=$!
  for _ in $(seq 1 50); do [ -f "$WORK/port" ] && break; sleep 0.1; done
  API_URL="http://127.0.0.1:$(cat "$WORK/port")/v1"
  : > "$WORK/log.jsonl"
}
stop_mock() { kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null; rm -f "$WORK/port"; }
run_reg() { # <home> [args...] ; sets OUT, RC
  local home="$1"; shift
  OUT="$(CRABMAIL_HOME="$home" CRABMAIL_API_URL="$API_URL" "$SCRIPT" "$@" 2>&1)"
  RC=$?
}
perm() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# --- 1. approved: pending -> slow_down(429) -> pending -> approved ---------
start_mock approved
H1="$WORK/h1"
run_reg "$H1" --name lola --runtime test-runtime
check "approved: exit 0" [ "$RC" -eq 0 ]
check "approved: prints verification_url" grep -q "approve?code=ABCD-1234" <<<"$OUT"
check "approved: prints user_code" grep -q "ABCD-1234" <<<"$OUT"
check "approved: prints address" grep -q "lola@acme.example.test" <<<"$OUT"
check "approved: device_code never printed" bash -c '! grep -q dev_secret_123 <<<"$1"' _ "$OUT"
check "approved: api_key never printed" bash -c '! grep -q amp_test_sk_secret <<<"$1"' _ "$OUT"
check "approved: config address" [ "$(jq -r .address "$H1/config.json")" = "lola@acme.example.test" ]
check "approved: config method device" [ "$(jq -r .registration_method "$H1/config.json")" = "device" ]
check "approved: pending file removed" [ ! -f "$H1/device-request.json" ]
check "approved: approval-link file removed" [ ! -f "$H1/approval-link.json" ]
check "perms: home 700" [ "$(perm "$H1")" = "700" ]
check "perms: keys 700" [ "$(perm "$H1/keys")" = "700" ]
check "perms: private.pem 600" [ "$(perm "$H1/keys/private.pem")" = "600" ]
check "perms: config.json 600" [ "$(perm "$H1/config.json")" = "600" ]
check "create body: agent_name+runtime, no private key" \
  bash -c 'jq -se '\''.[0].body.agent_name=="lola" and .[0].body.runtime=="test-runtime" and (.[0].body|has("private_key")|not)'\'' "$1" >/dev/null' _ "$WORK/log.jsonl"
check "private key material never sent" \
  bash -c '! grep -q "PRIVATE KEY" "$1"' _ "$WORK/log.jsonl"
KEY_HASH_1="$(sha256sum "$H1/keys/private.pem" | cut -d' ' -f1)"

# --- 2. idempotent rerun: existing config, zero new requests ---------------
: > "$WORK/log.jsonl"
run_reg "$H1" --name lola
check "rerun: exit 0" [ "$RC" -eq 0 ]
check "rerun: returns existing address" grep -q "Already registered as: lola@acme.example.test" <<<"$OUT"
check "rerun: no API requests" [ ! -s "$WORK/log.jsonl" ]
check "rerun: private key untouched" \
  [ "$(sha256sum "$H1/keys/private.pem" | cut -d' ' -f1)" = "$KEY_HASH_1" ]
stop_mock

# --- 3. denied --------------------------------------------------------------
start_mock denied
H3="$WORK/h3"
run_reg "$H3" --name lola
check "denied: exit 3" [ "$RC" -eq 3 ]
check "denied: clear message" grep -qi "declined" <<<"$OUT"
check "denied: no config" [ ! -f "$H3/config.json" ]
check "denied: pending removed" [ ! -f "$H3/device-request.json" ]
KEY_HASH_3="$(sha256sum "$H3/keys/private.pem" | cut -d' ' -f1)"
stop_mock

# --- 4. expired; keypair reused across the retry ----------------------------
start_mock expired
run_reg "$H3" --name lola
check "expired: exit 4" [ "$RC" -eq 4 ]
check "expired: clear message" grep -qi "expired" <<<"$OUT"
check "expired: no config" [ ! -f "$H3/config.json" ]
check "keypair reused, never overwritten" \
  [ "$(sha256sum "$H3/keys/private.pem" | cut -d' ' -f1)" = "$KEY_HASH_3" ]
stop_mock

# --- 5. resume: persisted device_code, no new create ------------------------
start_mock resume
H5="$WORK/h5"; mkdir -p "$H5"; chmod 700 "$H5"
jq -n --arg api_url "$API_URL" --argjson expires_at "$(( $(date +%s) + 600 ))" \
  '{device_code:"dev_secret_123", user_code:"ABCD-1234",
    verification_url:"https://app.example.test/approve?code=ABCD-1234",
    agent_name:"lola", api_url:$api_url, expires_at:$expires_at,
    poll_interval:0}' > "$H5/device-request.json"
chmod 600 "$H5/device-request.json"
run_reg "$H5" --name lola
check "resume: exit 0" [ "$RC" -eq 0 ]
check "resume: prints link again" grep -q "ABCD-1234" <<<"$OUT"
check "resume: approved address saved" [ "$(jq -r .address "$H5/config.json")" = "lola@acme.example.test" ]
check "resume: no create request, poll only" \
  bash -c 'jq -se '\''length==1 and .[0].path=="/v1/auth/device-requests/poll"'\'' "$1" >/dev/null' _ "$WORK/log.jsonl"
stop_mock

# --- 6. uk_ fallback ---------------------------------------------------------
start_mock approved
H6="$WORK/h6"
run_reg "$H6" --user-key uk_test123 --tenant acme --name lola
check "uk_: exit 0" [ "$RC" -eq 0 ]
check "uk_: address saved" [ "$(jq -r .address "$H6/config.json")" = "lola@acme.example.test" ]
check "uk_: method recorded" [ "$(jq -r .registration_method "$H6/config.json")" = "user-key" ]
stop_mock

# --- 7. API not deployed yet: honest 404 ------------------------------------
start_mock notdeployed
H7="$WORK/h7"
run_reg "$H7" --name lola
check "404: exit 1" [ "$RC" -eq 1 ]
check "404: says not deployed + fallback" grep -qi "not available" <<<"$OUT"
check "404: no config/pending left" bash -c '[ ! -f "$1/config.json" ] && [ ! -f "$1/device-request.json" ]' _ "$H7"
stop_mock

# --- 8. crc_ one-time code fallback (no tenant needed) -----------------------
start_mock approved
H8="$WORK/h8"
run_reg "$H8" --code crc_test123 --name lola
check "crc_: exit 0" [ "$RC" -eq 0 ]
check "crc_: address saved" [ "$(jq -r .address "$H8/config.json")" = "lola@acme.example.test" ]
check "crc_: method recorded" [ "$(jq -r .registration_method "$H8/config.json")" = "one-time-code" ]
stop_mock

# --- 9. approval-link.json while waiting: link + code, never the device_code --
start_mock waiting
H9="$WORK/h9"
CRABMAIL_HOME="$H9" CRABMAIL_API_URL="$API_URL" "$SCRIPT" --name lola >/dev/null 2>&1 &
REG_PID=$!
for _ in $(seq 1 50); do [ -f "$H9/approval-link.json" ] && break; sleep 0.1; done
check "link file: written while waiting" [ -f "$H9/approval-link.json" ]
check "link file: verification_url" [ "$(jq -r .verification_url "$H9/approval-link.json")" = "https://app.example.test/approve?code=ABCD-1234" ]
check "link file: user_code" [ "$(jq -r .user_code "$H9/approval-link.json")" = "ABCD-1234" ]
check "link file: no device_code" bash -c '! grep -q dev_secret_123 "$1"' _ "$H9/approval-link.json"
check "link file: 600" [ "$(perm "$H9/approval-link.json")" = "600" ]
kill "$REG_PID" 2>/dev/null; wait "$REG_PID" 2>/dev/null
stop_mock

echo ""
if [ "$FAILURES" -eq 0 ]; then echo "ALL TESTS PASSED"; else echo "$FAILURES FAILURES"; exit 1; fi
