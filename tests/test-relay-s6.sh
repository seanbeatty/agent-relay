#!/usr/bin/env bash
# s6 (2026-11-22): outside-user readiness. CLAUDE_CONFIG_DIR, unnamed-session notes, relay check --require-bridge,
# relay.log rotation, UTC message ids. Offline: dir store, fake courier.
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R() { "$PY" "$ROOT/bin/relay" "$@"; }
pass=0; fail=0
ok()  { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '   FAIL  %s: %.300s\n' "$1" "$2"; fail=$((fail+1)); }
tmp="$(mktemp -d /tmp/rs6.XXXXXX)"; trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/state" "$tmp/cfg/sessions" "$tmp/cfg/projects"
export RELAY_STORE="dir:$tmp/store" RELAY_STATE_DIR="$tmp/state" XDG_CONFIG_HOME="$tmp/xdg" \
       RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost RELAY_CLAUDE_VERSION=9.9.9 PYTHONUNBUFFERED=1
cat > "$tmp/courier.sh" <<'C'
#!/usr/bin/env bash
printf '{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\n' "$1"
C
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"
SID=aaaa1111-2222-3333-4444-555566667777
printf '{"pid":1,"sessionId":"%s","name":"orch-a","status":"idle"}' "$SID" > "$tmp/cfg/sessions/1.json"
printf '{"pid":2,"sessionId":"bbbb1111-2222-3333-4444-555566667777","status":"idle"}' > "$tmp/cfg/sessions/2.json"

echo "== CLAUDE_CONFIG_DIR is honoured (no RELAY_SESSIONS_DIR / RELAY_PROJECTS_DIR set)"
export CLAUDE_CONFIG_DIR="$tmp/cfg"
out="$(R sessions 2>&1)"
printf '%s' "$out" | grep -q "orch-a" && ok "sessions reads \$CLAUDE_CONFIG_DIR/sessions" || bad "sessions" "$out"
out="$(R resolve orch-a --json 2>&1)"; rc=$?
[ $rc = 0 ] && printf '%s' "$out" | grep -q "$SID" && ok "resolve finds it" || bad "resolve" "rc=$rc $out"
mkdir -p "$tmp/cfg/projects/-w-x"; : > "$tmp/cfg/projects/-w-x/$SID.jsonl"
got="$(PYTHONPATH="$ROOT/bin" "$PY" -c "from relaylib import session_inbox as s;print(s.transcript_for('$SID'))")"
[ "$got" = "$tmp/cfg/projects/-w-x/$SID.jsonl" ] && ok "transcripts looked up under \$CLAUDE_CONFIG_DIR/projects" || bad "transcript_for" "$got"
got="$(PYTHONPATH="$ROOT/bin" "$PY" -c "from relaylib import session_inbox as s;print(len(s.registry(None, True)))")"
[ "$got" = 2 ] && ok "session_inbox.registry default dir follows it" || bad "registry" "$got"

echo "== unnamed sessions are reported, not silently skipped"
printf '%s' "$out" >/dev/null
out="$(R sessions 2>&1)"
printf '%s' "$out" | grep -q "1 live session on this host has no name" && printf '%s' "$out" | grep -q -- "--name" \
  && ok "sessions says one unnamed session is skipped and how to name it" || bad "sessions note" "$out"
out="$(R resolve bbbb1111 --json 2>&1)"; rc=$?
printf '%s' "$out" | grep -q '"unnamed_skipped": 1' && [ $rc = 3 ] && ok "resolve --json carries unnamed_skipped" || bad "resolve json" "rc=$rc $out"
out="$(R resolve nobody 2>&1)"
printf '%s' "$out" | grep -q "no name" && ok "resolve (text) says so" || bad "resolve text" "$out"
out="$(R ls 2>&1)"
printf '%s' "$out" | grep -q "no name" && ok "ls says so" || bad "ls note" "$out"
rm "$tmp/cfg/sessions/2.json"
out="$(R sessions 2>&1)"
printf '%s' "$out" | grep -q "no name" && bad "no note when all named" "$out" || ok "no note when every session is named"

echo "== relay check --require-bridge"
R check testhost orch-a --timeout 60 --interval 0.2 --require-bridge > "$tmp/o1" 2>&1 & CP=$!
for _ in $(seq 1 50); do grep -q '^queued ' "$tmp/o1" 2>/dev/null && break; sleep 0.2; done
ID="$(sed -n 's/^queued \([^ ]*\) .*/\1/p' "$tmp/o1")"
for _ in $(seq 1 15); do R poll --once >/dev/null 2>&1; R status "$ID" 2>/dev/null | grep -q "verdict: DELIVERED" && break; done
wait $CP; rc=$?
[ $rc = 7 ] && ok "courier delivery -> exit 7" || bad "exit 7" "rc=$rc $(cat "$tmp/o1")"
grep -q "not the relay-inbox bridge" "$tmp/o1" && grep -q "via=courier" "$tmp/o1" && ok "says it was courier" || bad "message" "$(cat "$tmp/o1")"
R check testhost orch-a --timeout 60 --interval 0.2 --require-bridge > "$tmp/o2" 2>&1 & CP=$!
for _ in $(seq 1 50); do grep -q '^queued ' "$tmp/o2" 2>/dev/null && break; sleep 0.2; done
ID2="$(sed -n 's/^queued \([^ ]*\) .*/\1/p' "$tmp/o2")"
"$PY" - "$tmp/store/relay/receipts/$ID2.json" <<'EOF'
import json, sys, time
p = sys.argv[1]
r = json.load(open(p)); n = time.time()
r["events"] = [{"status": "queued", "epoch": n}, {"status": "delivered", "via": "bridge", "epoch": n + 1},
               {"status": "read", "epoch": n + 2}]
r["sent_epoch"] = n
json.dump(r, open(p, "w"))
EOF
wait $CP; rc=$?
[ $rc = 0 ] && ok "bridge delivery + read -> exit 0" || bad "exit 0" "rc=$rc $(cat "$tmp/o2")"
R check testhost '*' --require-bridge >/dev/null 2>&1; [ $? = 2 ] && ok "flag does not loosen usage checks" || bad "usage" "rc"

echo "== relay.log rotates by size"
RELAY_LOG_MAX_BYTES=300 PYTHONPATH="$ROOT/bin" "$PY" -c "
from relaylib.relay_transport import log
for i in range(40): log('line %d %s' % (i, 'x' * 40))"
sz=$(wc -c < "$tmp/state/relay.log")
[ -f "$tmp/state/relay.log.1" ] && [ "$sz" -le 400 ] && ok "rotated to relay.log.1, live file stays small ($sz bytes)" || bad "rotation" "size=$sz $(ls "$tmp/state")"
grep -q "line 39" "$tmp/state/relay.log" && ok "newest line is in relay.log" || bad "newest" "$(tail -2 "$tmp/state/relay.log")"

echo "== message ids are UTC whatever the local zone"
a="$(date -u +%Y%m%dT%H)"
ID3="$(TZ=Pacific/Auckland R send testhost orch-a "utc probe" 2>/dev/null | sed -n 's/^queued \([^ ]*\) .*/\1/p')"
b="$(date -u +%Y%m%dT%H)"
p="${ID3:0:11}"
{ [ "$p" = "$a" ] || [ "$p" = "$b" ]; } && ok "id prefix $p is the UTC hour" || bad "utc id" "id=$ID3 utc=$a"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
