#!/usr/bin/env bash
# relay: a store outage on the sender NOTICE after a re-route or fallback hand-off must not abort the poll.
# The abort used to leave the inbox key and skip the dispatched ledger, so the next poll delivered the message again.
# Credential-free: directory store whose put() raises Unreachable for notice keys, fake registry, fake courier and fallback.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
pass=0; fail=0
t() { # name, expected_exit, expected_substring, command...
  local name="$1" want="$2" needle="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "$want" ] && { [ -z "$needle" ] || printf '%s' "$out" | grep -qF -- "$needle"; }; then
    printf '   PASS  %-60s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-60s exit %s (want %s), out: %.200s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
tmp="$(mktemp -d /tmp/rnotify.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store/relay/inbox/testhost" "$tmp/store/relay/receipts" "$tmp/sess" "$tmp/state" "$tmp/fb"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_HOST=testhost RELAY_PROJECTS_DIR="$tmp/proj"
export RELAY_PERSONA_CACHE="$tmp/pcache/personas.json" RELAY_CONFIG="$tmp/cfg.json" FB_DIR="$tmp/fb" COURIER_LOG="$tmp/courier.log"
cat > "$tmp/fb.sh" <<'EOF'
#!/usr/bin/env bash
n=$(ls "$FB_DIR" | wc -l); cat > "$FB_DIR/call-$((n+1)).json"
EOF
cat > "$tmp/courier.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"aaaabbbb-0000","to":"%s"}\n' "$1"
EOF
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"
printf '{"personas":["alpha"],"undeliverable_cmd":["bash","%s/fb.sh"]}' "$tmp" > "$tmp/cfg.json"
LIVE=$$; DEAD=99999999
sess() { printf '{"pid":%s,"sessionId":"%s","name":"%s","agent":"%s","startedAt":%s,"status":"idle","cwd":"/w/a"}' "$4" "$2" "$3" "alpha" "$5" > "$tmp/sess/$1.json"; }
sess 4 aaaa3333-0000 alpha-dead $DEAD 50      # registry still names it; its pid is gone
put() {
  "$PY" - "$tmp/store/relay/inbox/testhost" "$@" <<'EOF'
import json, sys, time
d, mid, to = sys.argv[1], sys.argv[2], sys.argv[3]
json.dump({"id": mid, "to": to, "host": "testhost", "text": "please look at X", "from": "sender-s", "from_sid": "cccc1111-0000",
           "from_host": "senderhost", "sent_at": "x", "sent_epoch": time.time() - 400}, open(f"{d}/{mid}.json", "w"))
import os
_p = os.path.join(os.environ["RELAY_STATE_DIR"], "first-seen.json")   # this poller first saw it `age` s ago
try: _fs = json.load(open(_p))
except Exception: _fs = {}
_fs[mid] = time.time() - 400
os.makedirs(os.path.dirname(_p), exist_ok=True); json.dump(_fs, open(_p, "w"))
EOF
}
# poll twice with a store whose notice puts (relay/inbox/senderhost/...) raise Unreachable, as an R2 blip would
P2() {
  "$PY" - "$ROOT" <<'EOF'
import sys, os
sys.path.insert(0, os.path.join(sys.argv[1], "bin"))
from relaylib import relay_poll, relay_transport
from relaylib.relay_transport import Unreachable
class Flaky(relay_transport.DirStore):
    def put(self, key, data):
        if key.startswith("relay/inbox/senderhost/"):
            raise Unreachable("simulated store outage")
        return super().put(key, data)
st = Flaky(os.environ["RELAY_STORE"].split(":", 1)[1])
seen = {}
for _ in range(2):
    try:
        relay_poll.poll_once(st, "testhost", seen)
    except Exception as e:
        print("poll aborted:", type(e).__name__, e)
EOF
}
ncourier() { grep -c "please look at X" "$COURIER_LOG" || true; }
nfb() { ls "$tmp/fb" | wc -l | tr -d ' '; }
queued() { [ -e "$tmp/store/relay/inbox/testhost/$1.json" ] && echo queued || echo gone; }

echo "== re-route: notice put fails after the courier delivered"
sess 2 aaaa2222-0000 alpha-new $LIVE 200
: > "$COURIER_LOG"
put 20261116T000001-nnnn01 aaaa3333
P2 > "$tmp/p2.out" 2>&1
t "poll does not abort on the notice outage"            1 "" grep -q aborted "$tmp/p2.out"
t "delivered exactly once"                              0 "1" ncourier
t "inbox copy removed"                                  0 "gone" queued 20261116T000001-nnnn01

echo "== fallback: notice put fails after undeliverable_cmd ran"
rm -f "$tmp/sess/2.json"
put 20261116T000002-nnnn02 aaaa3333
P2 > "$tmp/p2.out" 2>&1
t "poll does not abort on the notice outage"            1 "" grep -q aborted "$tmp/p2.out"
t "fallback ran exactly once"                           0 "1" nfb
t "inbox copy removed"                                  0 "gone" queued 20261116T000002-nnnn02

echo
echo "relay-notify-outage: $pass passed, $fail failed"
[ "$fail" = 0 ]
