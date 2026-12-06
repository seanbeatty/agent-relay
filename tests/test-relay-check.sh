#!/usr/bin/env bash
# relay check (2026-10-27): live round-trip canary. Hermetic here: dir store, fake courier,
# fake transcript. Proves the verdicts and the checks.log line, not real Claude delivery.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R() { "$PY" "$ROOT/bin/relay" "$@"; }
pass=0; fail=0
ok()  { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '   FAIL  %s: %.300s\n' "$1" "$2"; fail=$((fail+1)); }
tmp="$(mktemp -d /tmp/rchk.XXXXXX)"; trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state" "$tmp/proj/-w-orch"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg"; export RELAY_CONFIG="$tmp/relay-config.json"
printf '{"personas":["alpha","beta","gamma"],"host_aliases":{"east":"host-east","west":"host-west"}}' > "$tmp/relay-config.json"
export RELAY_PROJECTS_DIR="$tmp/proj" RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost RELAY_CLAUDE_VERSION=9.9.9 PYTHONUNBUFFERED=1
cat > "$tmp/courier.sh" <<'C'
#!/usr/bin/env bash
printf '{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\n' "$1"
C
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"
SID=aaaa1111-2222-3333-4444-555566667777
printf '{"pid":1,"sessionId":"%s","name":"orch-a","agent":"gamma","status":"idle","messagingSocketPath":"/nope"}' \
  "$SID" > "$tmp/sess/1.json"
T="$tmp/proj/-w-orch/$SID.jsonl"
pollto() { for _ in $(seq 1 15); do R poll --once >/dev/null 2>&1; R status "$1" 2>/dev/null | grep -q "$2" && return 0; done; return 1; }
waitfor() { for _ in $(seq 1 50); do grep -q "$2" "$1" 2>/dev/null && return 0; sleep 0.2; done; return 1; }

echo "== usage"
R check 2>/dev/null; [ $? = 2 ] && ok "no args -> exit 2" || bad "no args -> exit 2" "rc"
R check all orch-a 2>/dev/null; [ $? = 2 ] && ok "all refused (one host only)" || bad "all refused" "rc"
R check testhost '*' 2>/dev/null; [ $? = 2 ] && ok "* refused (one target only)" || bad "* refused" "rc"

echo "== never delivered (no poller runs) -> exit 6"
out="$(R check testhost orch-a --timeout 1 --interval 0.2 2>&1)"; rc=$?
[ $rc = 6 ] && ok "exit 6" || bad "exit 6" "rc=$rc $out"
printf '%s' "$out" | grep -q "NOT_DELIVERED:queued" && ok "verdict NOT_DELIVERED:queued" || bad "verdict" "$out"

echo "== round trip to READ -> exit 0"
R check testhost orch-a --timeout 120 --interval 0.2 > "$tmp/out" 2>&1 & CPID=$!
waitfor "$tmp/out" '^queued ' || bad "check queued" "$(cat "$tmp/out")"
ID="$(sed -n 's/^queued \([^ ]*\) .*/\1/p' "$tmp/out")"
pollto "$ID" "verdict: DELIVERED" || bad "delivered" "$(R status "$ID" 2>&1)"
printf '%s\n' "{\"type\":\"user\",\"isSidechain\":false,\"message\":{\"content\":\"[relay from x, id $ID]\\ncanary\"},\"timestamp\":\"2026-10-27T09:00:05Z\"}" > "$T"
pollto "$ID" "verdict: READ" || bad "read" "$(R status "$ID" 2>&1)"
wait $CPID; rc=$?
[ $rc = 0 ] && ok "exit 0" || bad "exit 0" "rc=$rc $(cat "$tmp/out")"
grep -q "check $ID: READ" "$tmp/out" && ok "prints READ with the id" || bad "READ line" "$(cat "$tmp/out")"
grep -q "via=courier" "$tmp/out" && ok "names the delivery path" || bad "via" "$(cat "$tmp/out")"
L="$(grep "$ID" "$tmp/state/checks.log")"
printf '%s' "$L" | awk -F'\t' '$6=="READ" && $7!="" && $8!="" && $10=="9.9.9"{f=1} END{exit !f}' \
  && ok "checks.log: READ, both latencies, claude version" || bad "checks.log line" "$L"

echo "== delivered, never read -> exit 5 (stops at unread, not at the timeout)"
R check testhost orch-a --timeout 120 --interval 0.2 > "$tmp/out2" 2>&1 & CPID=$!
waitfor "$tmp/out2" '^queued ' || bad "check2 queued" "$(cat "$tmp/out2")"
ID2="$(sed -n 's/^queued \([^ ]*\) .*/\1/p' "$tmp/out2")"
pollto "$ID2" "verdict: DELIVERED" || bad "delivered2" "$(R status "$ID2" 2>&1)"
RELAY_READ_WINDOW=0 R poll --once >/dev/null 2>&1   # poller gives up watching -> unread (terminal)
wait $CPID; rc=$?
[ $rc = 5 ] && ok "exit 5" || bad "exit 5" "rc=$rc $(cat "$tmp/out2")"
grep -q "DELIVERED_NOT_READ" "$tmp/out2" && ok "verdict DELIVERED_NOT_READ" || bad "verdict" "$(cat "$tmp/out2")"
[ "$(wc -l < "$tmp/state/checks.log")" -eq 3 ] && ok "one log line per run" || bad "log lines" "$(cat "$tmp/state/checks.log")"

echo "== store error after a courier hand-off does not redeliver (2026-10-27 live duplicate)"
export COURIER_LOG="$tmp/courier.log"; : > "$COURIER_LOG"
cat > "$tmp/courier.sh" <<'C'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\n' "$1"
C
ID3="$(R send testhost orch-a "dup probe" 2>/dev/null | sed -n 's/^queued \([^ ]*\) .*/\1/p')"
cp "$tmp/store/relay/inbox/testhost/$ID3.json" "$tmp/leftover.json"
mv "$tmp/store/relay/receipts" "$tmp/receipts.bak"; : > "$tmp/store/relay/receipts"   # receipt puts now fail
R poll --once >/dev/null 2>&1
for _ in 1 2 3 4 5 6 7 8 9 10; do R poll --once >/dev/null 2>&1; done
n="$(grep -c . "$COURIER_LOG")"
[ "$n" = 1 ] && ok "receipt put fails: courier called once, not per poll" || bad "courier once" "calls=$n"
[ ! -e "$tmp/store/relay/inbox/testhost/$ID3.json" ] && ok "inbox copy removed despite the receipt error" || bad "inbox rm" "still there"
cp "$tmp/leftover.json" "$tmp/store/relay/inbox/testhost/$ID3.json"                  # rm 'failed' last time
R poll --once >/dev/null 2>&1
n="$(grep -c . "$COURIER_LOG")"
[ "$n" = 1 ] && ok "leftover inbox copy of a handed-off id is not redelivered" || bad "leftover" "calls=$n"
[ ! -e "$tmp/store/relay/inbox/testhost/$ID3.json" ] && ok "leftover copy cleaned up" || bad "leftover rm" "still there"
grep -q "already handed off" "$tmp/state/relay.log" 2>/dev/null && ok "logged as already handed off" || bad "log" "$(tail -3 "$tmp/state/relay.log" 2>&1)"
rm -f "$tmp/store/relay/receipts"; mv "$tmp/receipts.bak" "$tmp/store/relay/receipts"

echo "== resolve"
J="$(R resolve orch-a --json)"; rc=$?
[ $rc = 0 ] && printf '%s' "$J" | "$PY" -c 'import json,sys;d=json.load(sys.stdin);assert d=={"ok":True,"name":"orch-a","sessionId":"'$SID'"}'   && ok "resolve by name: ok json, exit 0" || bad "resolve name" "rc=$rc $J"
J="$(R resolve gamma --json)"; rc=$?
[ $rc = 0 ] && printf '%s' "$J" | grep -q '"name": "orch-a"' && ok "resolve by persona" || bad "resolve persona" "rc=$rc $J"
J="$(R resolve nobody --json)"; rc=$?
[ $rc = 3 ] && printf '%s' "$J" | "$PY" -c 'import json,sys;d=json.load(sys.stdin);assert d["ok"] is False and d["status"]=="no-target" and d["live"]==["orch-a"] and d["detail"]'   && ok "resolve no-target: json with live list, exit 3" || bad "resolve no-target" "rc=$rc $J"
printf '{"pid":1,"sessionId":"bbbb1111-2222-3333-4444-555566667777","name":"orch-b","agent":"gamma","status":"idle"}' > "$tmp/sess/2.json"
J="$(R resolve gamma --json)"; rc=$?
[ $rc = 3 ] && printf '%s' "$J" | "$PY" -c 'import json,sys;d=json.load(sys.stdin);assert d["status"]=="ambiguous" and d["live"]==["orch-a","orch-b"]'   && ok "resolve ambiguous persona: status ambiguous, exit 3" || bad "resolve ambiguous" "rc=$rc $J"
R resolve >/dev/null 2>&1; [ $? = 2 ] && ok "resolve with no arg: exit 2" || bad "resolve usage" "rc"
rm -f "$tmp/sess/2.json"

echo "relay check: $pass passed, $fail failed"
[ $fail = 0 ]
