#!/usr/bin/env bash
# relay v2: bridge spool delivery (no model call), event receipts, transcript read receipts,
# . Credential-free: directory store, fake registry, fake inbox socket.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R()  { "$PY" "$ROOT/bin/relay" "$@"; }
RI() { "$PY" "$ROOT/bin/relay-inbox" "$@"; }
pass=0; fail=0
t() { # name, expected_exit, expected_substring, command...
  local name="$1" want="$2" needle="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "$want" ] && { [ -z "$needle" ] || printf '%s' "$out" | grep -qF -- "$needle"; }; then
    printf '   PASS  %-52s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-52s exit %s (want %s), out: %.160s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
nt() { # name, unwanted_substring, command...  (passes when the output does NOT contain it)
  local name="$1" needle="$2"; shift 2
  local out; out="$("$@" 2>&1)"
  if printf '%s' "$out" | grep -qF -- "$needle"; then
    printf '   FAIL  %-52s found %s\n' "$name" "$needle"; fail=$((fail+1))
  else
    printf '   PASS  %-52s\n' "$name"; pass=$((pass+1))
  fi
}
tmp="$(mktemp -d /tmp/rv2.XXXXXX)"; trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state/bridges" "$tmp/proj/-w-orch"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg"; export RELAY_CONFIG="$tmp/relay-config.json"
printf '{"personas":["alpha","beta","gamma"],"host_aliases":{"east":"host-east","west":"host-west"}}' > "$tmp/relay-config.json"
export RELAY_PROJECTS_DIR="$tmp/proj" RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost
export COURIER_LOG="$tmp/courier.log"
cat > "$tmp/courier.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\n' "$1"
EOF
chmod +x "$tmp/courier.sh"
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"

SOCK="$tmp/in.sock"; SID=aaaa1111-2222-3333-4444-555566667777
# fake inbox: accept one connection, save what arrives, exit
inbox() { rm -f "$SOCK"  # a stale socket file from the previous inbox would satisfy the wait below before the new one binds
  "$PY" - "$SOCK" "$tmp/received" <<'EOF' &
import socket, sys, os
p, out = sys.argv[1], sys.argv[2]
try: os.unlink(p)
except FileNotFoundError: pass
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(p); s.listen(1); s.settimeout(20)
c, _ = s.accept(); data = b""
c.settimeout(2)
try:
    while True:
        b = c.recv(65536)
        if not b: break
        data += b
except Exception: pass
open(out, "ab").write(data)
EOF
  for _ in $(seq 150); do [ -S "$SOCK" ] && break; sleep 0.1; done; }
printf '{"pid":1,"sessionId":"%s","name":"orch-a","agent":"gamma","status":"idle","messagingSocketPath":"%s"}' \
  "$SID" "$SOCK" > "$tmp/sess/1.json"
printf '{"pid":1,"sessionId":"bbbb2222-0000","name":"nobridge","agent":"alpha","status":"idle","messagingSocketPath":"/nope"}' \
  > "$tmp/sess/2.json"
bridge_on() { printf '{"pid":1,"sid":"%s","sock":"%s","at":"x"}' "$SID" "$SOCK" > "$tmp/state/bridges/$SID.json"; }
id_of() { sed -n 's/^queued \([^ ]*\) .*/\1/p'; }
T="$tmp/proj/-w-orch/$SID.jsonl"

echo "== session_inbox.post into a fake AF_UNIX inbox"
inbox
t "post returns ok on a clean write" 0 "True" "$PY" -c "
import sys; sys.path.insert(0,'$ROOT/bin'); from relaylib import session_inbox as s; print(s.post('$SOCK','tok-123','hello')[0])"
wait
t "auth line first, with the given token"   0 '{"type": "auth", "token": "tok-123"}' head -1 "$tmp/received"
t "user line second, text verbatim"         0 '"content": "hello"' sed -n 2p "$tmp/received"
t "post to a missing socket is a clean False" 0 "False" "$PY" -c "
import sys; sys.path.insert(0,'$ROOT/bin'); from relaylib import session_inbox as s; print(s.post('$tmp/none.sock','t','x')[0])"
: > "$tmp/received"

echo "== send: queued is an event, with a timestamp"
ID=$(R send testhost orch-a "first message" 2>/dev/null | id_of)
t "status right after send says queued"     0 "queued     20" R status "$ID"
t "verdict: not delivered yet"              0 "verdict: NOT DELIVERED (queued)" R status "$ID"

echo "== poll with a live bridge: spool, no model call"
bridge_on; : > "$COURIER_LOG"
R poll --once >/dev/null 2>&1
t "message spooled for the session"         0 "$ID" ls "$tmp/state/spool/$SID"
t "courier NOT called"                      0 "" test ! -s "$COURIER_LOG"
inbox
CLAUDE_CODE_MESSAGING_TOKEN=tok-xyz RELAY_INBOX_ONCE=1 RI run --sid "$SID" --sock "$SOCK" ; wait
t "bridge posted with the session's own token" 0 '"token": "tok-xyz"' cat "$tmp/received"
t "delivered text carries the id (exact read match)" 0 "id $ID]" cat "$tmp/received"
t "bridge wrote a done marker"              0 '"ok": true' cat "$tmp/state/spool/$SID/done/$ID.json"
R poll --once >/dev/null 2>&1
t "delivered event, via bridge"             0 "[bridge]" R status "$ID"
t "delivered-but-unread is NOT shown as success" 0 "verdict: DELIVERED, NOT READ after 0 min" R status "$ID"
t "list view flags NOT READ"                0 "NOT READ" R status
t "top-level status stays v1-compatible"    0 '"status": "delivered"' R status "$ID"

echo "== read receipt from the transcript"
printf '%s\n' "{\"type\":\"assistant\",\"isSidechain\":false,\"message\":{\"content\":\"quoting $ID\"},\"timestamp\":\"2026-10-22T09:00:00Z\"}" > "$T"
printf '%s\n' "{\"type\":\"user\",\"isSidechain\":true,\"message\":{\"content\":\"[relay ... id $ID]\"},\"timestamp\":\"2026-10-22T09:00:01Z\"}" >> "$T"
R poll --once >/dev/null 2>&1
nt "assistant quoting the id is not a read"   "verdict: READ" R status "$ID"
printf '%s' "{\"type\":\"user\",\"isSidechain\":false,\"origin\":{\"kind\":\"peer\"},\"message\":{\"content\":\"[relay from x, id $ID]\\nfirst message\"},\"timestamp\":\"2026-10-22T09:00:05Z\"}" >> "$T"
R poll --once >/dev/null 2>&1
nt "a half-written last line is not read yet"  "verdict: READ" R status "$ID"
printf '\n' >> "$T"
R poll --once >/dev/null 2>&1
t "consumed user turn -> READ"              0 "verdict: READ" R status "$ID"
t "read event carries the transcript time"  0 "transcript 2026-10-22T09:00:05Z" R status "$ID"
t "three events, in order" 0 "queued delivered read" sh -c "\"$PY\" -c \"import json;r=json.load(open('$tmp/store/relay/receipts/$ID.json'));print(' '.join(e['status'] for e in r['events']))\""

echo "== no bridge"
ID2=$(R send testhost nobridge "second" 2>/dev/null | id_of)
RELAY_COURIER_FALLBACK=0 R poll --once >/dev/null 2>&1
t "fallback off -> waits as no-bridge"      0 "no-bridge" R status "$ID2"
: > "$COURIER_LOG"
R poll --once >/dev/null 2>&1
t "fallback on (default) -> courier, marked" 0 "[courier]" R status "$ID2"
t "courier really was the path"             0 "nobridge" cat "$COURIER_LOG"
RELAY_READ_WINDOW=0 R poll --once >/dev/null 2>&1
t "never read -> unread, still not success" 0 "(gave up watching)" R status "$ID2"

echo "== bridge for a stale socket does not count"
ID3=$(R send testhost orch-a "third" 2>/dev/null | id_of)
printf '{"pid":1,"sid":"%s","sock":"/old.sock","at":"x"}' "$SID" > "$tmp/state/bridges/$SID.json"
RELAY_COURIER_FALLBACK=0 R poll --once >/dev/null 2>&1
t "bridge on an old socket -> no-bridge"    0 "no-bridge" R status "$ID3"

echo "== relay-inbox ensure (hook side)"
t "no token in env -> exits 0, starts nothing" 0 "" sh -c "echo '{\"session_id\":\"$SID\"}' | env -u CLAUDE_CODE_MESSAGING_TOKEN \"$PY\" \"$ROOT/bin/relay-inbox\" ensure"
rm -f "$tmp/state/bridges/$SID.json"
t "with socket+token -> would start a bridge" 0 "would start: run --sid $SID" sh -c "echo '{\"session_id\":\"$SID\"}' | CLAUDE_CODE_MESSAGING_SOCKET=$SOCK CLAUDE_CODE_MESSAGING_TOKEN=t RELAY_INBOX_NOSPAWN=1 \"$PY\" \"$ROOT/bin/relay-inbox\" ensure"
bridge_on
t "live bridge already -> no second one"     0 "" sh -c "out=\$(echo '{\"session_id\":\"$SID\"}' | CLAUDE_CODE_MESSAGING_SOCKET=$SOCK CLAUDE_CODE_MESSAGING_TOKEN=t RELAY_INBOX_NOSPAWN=1 \"$PY\" \"$ROOT/bin/relay-inbox\" ensure); [ -z \"\$out\" ]"
t "status lists the bridge"                  0 "alive" RI status

echo "== v1 receipts still render"
mkdir -p "$tmp/store/relay/receipts"
printf '{"id":"old-1","to":"x","host":"testhost","status":"delivered","detail":"v1","at":"t"}' > "$tmp/store/relay/receipts/old-1.json"
t "v1 receipt without events"                0 "verdict: v1 receipt" R status old-1

echo "relay-v2: $pass passed, $fail failed"
[ "$fail" = 0 ]
