#!/usr/bin/env bash
# relay v3: status age fix, broadcast (all | h1,h2 | *), --urgent (queue order,
# escalation ladder, ack, read resolves), relay dash.
# Credential-free: directory store, fake courier, fake pager.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R()  { "$PY" "$ROOT/bin/relay" "$@"; }
pass=0; fail=0
t() { # name, expected_exit, expected_substring, command...
  local name="$1" want="$2" needle="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "$want" ] && { [ -z "$needle" ] || printf '%s' "$out" | grep -qF -- "$needle"; }; then
    printf '   PASS  %-56s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-56s exit %s (want %s), out: %.200s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
nt() { # name, unwanted_substring, command...
  local name="$1" needle="$2"; shift 2
  local out; out="$("$@" 2>&1)"
  if printf '%s' "$out" | grep -qF -- "$needle"; then
    printf '   FAIL  %-56s found %s\n' "$name" "$needle"; fail=$((fail+1))
  else
    printf '   PASS  %-56s\n' "$name"; pass=$((pass+1))
  fi
}
jq_() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$@"; }
tmp="$(mktemp -d /tmp/rv3.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state" "$tmp/proj/-w-a"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg"; export RELAY_CONFIG="$tmp/relay-config.json"
printf '{"personas":["alpha","beta","gamma"],"host_aliases":{"east":"host-east","west":"host-west"}}' > "$tmp/relay-config.json"
export RELAY_PROJECTS_DIR="$tmp/proj" RELAY_ASSUME_ALIVE=1 RELAY_HOST=h1
export COURIER_LOG="$tmp/courier.log" PAGE_LOG="$tmp/page.log"
cat > "$tmp/courier.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "$1" "$(printf '%s' "$2" | tail -1)" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\n' "$1"
EOF
cat > "$tmp/pager.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$PAGE_LOG"; exit 0
EOF
cat > "$tmp/badpager.sh" <<'EOF'
#!/usr/bin/env bash
echo "smtp down" >&2; exit 1
EOF
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"
SA=aaaa1111-2222-3333-4444-555566667777
printf '{"pid":1,"sessionId":"%s","name":"s-a","agent":"gamma"}' "$SA" > "$tmp/sess/1.json"
printf '{"pid":2,"sessionId":"bbbb2222-3333-4444-5555-666677778888","name":"s-b","agent":"alpha"}' > "$tmp/sess/2.json"
id_of() { sed -n 's/^queued \([^ ]*\) .*/\1/p' | head -1; }
rc_of() { cat "$tmp/store/relay/receipts/$1.json"; }
events_of() { jq_ "$tmp/store/relay/receipts/$1.json" "len(d['events'])"; }
poll() { RELAY_HOST="$1" "$PY" "$ROOT/bin/relay" poll --once >/dev/null 2>&1; }

echo "== relay status: no negative ages"
mkdir -p "$tmp/store/relay/receipts"
printf '{"id":"20261021T000000-v1v1v1","to":"x","host":"h1","status":"delivered","at":"t","detail":"v1"}' \
  > "$tmp/store/relay/receipts/20261021T000000-v1v1v1.json"
future=$("$PY" -c 'import time;print(time.time()+90)')
printf '{"id":"20261021T000001-skew01","to":"x","host":"h1","status":"delivered","at":"t","detail":"d","events":[{"status":"delivered","epoch":%s}]}' \
  "$future" > "$tmp/store/relay/receipts/20261021T000001-skew01.json"
t "v1 receipt (no events) says read is not tracked"     0 "v1 receipt: read not tracked" R status
nt "never prints a negative age"                         "NOT READ -" R status
t "clock skew from the other host clamps to 0m"          0 "NOT READ 0m" R status
t "timeline verdict also clamps"                         0 "NOT READ after 0 min" R status 20261021T000001-skew01
rm -f "$tmp/store/relay/receipts/"*

echo "== broadcast"
t "all with no heartbeats refuses (nowhere to fan out)"  1 "no host has ever sent a poller heartbeat" R send all s-a hi
poll h1; poll h2
t "heartbeat is v3 and says whether it can page the operator"    0 "False" jq_ "$tmp/store/relay/heartbeat/h1.json" "(d['version']==3, d['escalation'])[1]"
out="$(R send h1,h2 s-a "two hosts" 2>&1)"; B=$(printf '%s\n' "$out" | id_of)
t "one id, both hosts queued"                            0 "2" env OUT="$out" sh -c 'printf "%s\n" "$OUT" | grep -c "queued '"$B"'"'
t "per-host receipts <id>.<host>"                        0 "" test -f "$tmp/store/relay/receipts/$B.h1.json" -a -f "$tmp/store/relay/receipts/$B.h2.json"
t "broadcast record lists the hosts"                     0 "['h1', 'h2']" jq_ "$tmp/store/relay/broadcast/$B.json" "d['hosts']"
poll h1
t "h1 delivered"                                         0 "delivered" jq_ "$tmp/store/relay/receipts/$B.h1.json" "d['status']"
t "h2 still queued (its poller has not run)"             0 "queued" jq_ "$tmp/store/relay/receipts/$B.h2.json" "d['status']"
t "status <id> shows each host"                          0 "$B.h2" R status "$B"
t "status by short id finds the broadcast"               0 "$B.h1" R status "${B##*-}"
out="$(R send west,host-west s-a x 2>&1)"
t "aliases collapse to one host"                         0 "1" env OUT="$out" sh -c 'printf "%s\n" "$OUT" | grep -c "^queued"'
out="$(R send all s-b "everyone" 2>&1)"
t "all fans out to every host with a heartbeat"          0 "2" env OUT="$out" sh -c 'printf "%s\n" "$OUT" | grep -c "^queued"'

echo "== * = every live session on the host"
: > "$COURIER_LOG"
S=$(R send h1 '*' "to all sessions" 2>&1 | id_of)
poll h1
t "fanout receipt names the sessions"                    0 "s-a, s-b" jq_ "$tmp/store/relay/receipts/$S.json" "d['detail']"
t "one sub-receipt per session, delivered"               0 "delivered delivered" sh -c "echo \$(for n in s-a s-b; do $PY -c 'import json,sys;print(json.load(open(sys.argv[1]))[\"status\"])' $tmp/store/relay/receipts/$S~\$n.json; done)"
t "courier called once per session"                      0 "2" sh -c "grep -c 'to all sessions' '$COURIER_LOG'"
mv "$tmp/sess" "$tmp/sess.off"; mkdir "$tmp/sess"
N=$(R send h1 '*' "nobody home" 2>&1 | id_of)
poll h1; poll h1
t "* with no live session waits (no-target)"             0 "no-target" jq_ "$tmp/store/relay/receipts/$N.json" "d['status']"
t "...one receipt per status change, not per poll"       0 "2" events_of "$N"
NB=$(R send h1,h2 ghost "broadcast to nobody" 2>&1 | id_of)
poll h1; poll h1; poll h1
t "broadcast waiting: no receipt spam across polls"      0 "2" events_of "$NB.h1"
rm -rf "$tmp/sess"; mv "$tmp/sess.off" "$tmp/sess"

echo "== --urgent: queue order"
rm -rf "$tmp/store/relay/inbox"; : > "$COURIER_LOG"
R send h1 s-a "normal first" >/dev/null 2>&1; sleep 1
out="$(R send --urgent h1 s-a "urgent second" 2>&1)"; U0=$(printf '%s\n' "$out" | id_of)
t "send warns when no poller can page the operator"              0 "nobody will be paged" printf '%s' "$out"
poll h1
t "urgent jumps the queue"                               0 "urgent second" head -1 "$COURIER_LOG"
t "urgent flag carried on the receipt"                   0 "True" jq_ "$tmp/store/relay/receipts/$U0.json" "d.get('urgent')"
t "dash: no channel is said out loud"                    0 "NOBODY WILL BE PAGED" R dash
rm -rf "$tmp/store/relay/urgent"

echo "== --urgent: escalation ladder"
printf '{"rungs":[{"kind":"cmd","cmd":["bash","%s"],"after_min":0},{"kind":"cmd","cmd":["bash","%s"],"after_min":60}]}' \
  "$tmp/pager.sh" "$tmp/pager.sh" > "$tmp/state/escalate.json"
poll h1
t "heartbeat now says it can page"                       0 "True" jq_ "$tmp/store/relay/heartbeat/h1.json" "d['escalation']"
U1=$(R send --urgent --escalate-after 10 h1 s-a "not yet due" 2>&1 | id_of)
poll h1
t "not paged before escalate-after"                      1 "" test -s "$PAGE_LOG"
U2=$(R send --urgent --escalate-after 0 h2 s-a "h2 is dead" 2>&1 | id_of)
poll h1
t "a dead host's urgent mail is paged by a live poller"  0 "s-a@h2" cat "$PAGE_LOG"
t "page logged as send then result"                      0 "RESULT rung=0 sent" grep "$U2" "$tmp/state/relay.log"
t "marker keeps the page event"                          0 "sent" jq_ "$tmp/store/relay/urgent/$U2.json" "d['pages'][0]['status']"
poll h1
t "rung 1 is not repeated"                               0 "1" sh -c "grep -c 's-a@h2' '$PAGE_LOG'"
t "rung 2 waits for its own delay"                       0 "1" jq_ "$tmp/store/relay/urgent/$U2.json" "len(d['pages'])"
printf '{"rungs":[{"kind":"cmd","cmd":["bash","%s"],"after_min":0},{"kind":"cmd","cmd":["bash","%s"],"after_min":60}]}' \
  "$tmp/badpager.sh" "$tmp/pager.sh" > "$tmp/state/escalate.json"
: > "$PAGE_LOG"
U3=$(R send --urgent --escalate-after 0 h2 s-b "bad rung" 2>&1 | id_of)
poll h1
t "a failed rung escalates to the next at once"          0 "s-b@h2" cat "$PAGE_LOG"
t "...and the failure is kept"                           0 "failed sent" jq_ "$tmp/store/relay/urgent/$U3.json" "' '.join(p['status'] for p in d['pages'])"
t "ack stops the ladder"                                 0 "acked" R ack "${U3##*-}"
poll h1
t "acked marker moves to urgent-done"                    0 "acked by the operator" jq_ "$tmp/store/relay/urgent-done/$U3.json" "d['resolved']"
t "ack of an unknown id says so"                         1 "no open urgent message" R ack zzzzzz
: > "$PAGE_LOG"
U4=$(R send --urgent --escalate-after 0 h1 s-a "will be read" 2>&1 | id_of)
poll h1   # delivers; read check finds nothing yet; escalation is due -> paged once
printf '{"type":"user","isSidechain":false,"timestamp":"2026-10-22T13:00:00Z","message":{"content":"[relay from x via R2, sent t, id %s]\\nwill be read"}}\n' \
  "$U4" > "$tmp/proj/-w-a/$SA.jsonl"
poll h1
t "a read receipt resolves the urgent marker"            0 "read" jq_ "$tmp/store/relay/urgent-done/$U4.json" "d['resolved']"
poll h1
t "no page after it was read"                            0 "1" sh -c "grep -c 'will be read\|s-a@h1' '$PAGE_LOG'"

echo "== relay dash"
R send h1 s-a "fails" >/dev/null 2>&1
cat > "$tmp/fail.sh" <<'EOF'
#!/usr/bin/env bash
echo "courier exploded"
EOF
RELAY_DELIVER_CMD="bash $tmp/fail.sh" RELAY_HOST=h1 "$PY" "$ROOT/bin/relay" poll --once >/dev/null 2>&1
R dash --json > "$tmp/dash.json"
t "schema and summary"                                   0 "relay-dash/1" jq_ "$tmp/dash.json" "d['schema']"
t "stuck messages sort first"                            0 "True" jq_ "$tmp/dash.json" "d['messages'][0]['stuck']"
t "failed reads as words"                                0 "failed: resend by hand" jq_ "$tmp/dash.json" "[m['words'] for m in d['messages'] if m['status']=='failed'][0]"
t "unread delivered reads as words"                      0 "unread" jq_ "$tmp/dash.json" "' '.join(m['words'] for m in d['messages'])"
old=$("$PY" -c 'import time;print(time.time()-3600)')
printf '{"host":"h2","epoch":%s,"at":"x","version":3}' "$old" > "$tmp/store/relay/heartbeat/h2.json"
t "a silent poller shows DOWN with its age"              0 "DOWN or cut off from the store: last seen 60 min" R dash
t "queued mail to it says the poller is silent"          0 "poller has been silent" R dash
t "poll --once writes dash.json for the pane"            0 "relay-dash/1" sh -c "RELAY_HOST=h1 '$PY' '$ROOT/bin/relay' poll --once >/dev/null 2>&1; cat '$tmp/state/dash.json'"
# a v1 receipt (no events, no from): dated from `at`, not "0 min"; delivered is not called unread or stuck
v1at=$("$PY" -c 'import time;print(time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(time.time()-7200)))')
v1id=$("$PY" -c 'import time;print(time.strftime("%Y%m%dT%H%M%S", time.gmtime(time.time()-7260)))')-v1v1v1
printf '{"id":"%s","to":"old","host":"h1","status":"delivered","target":"old","at":"%s"}' "$v1id" "$v1at" > "$tmp/store/relay/receipts/$v1id.json"
R dash --json > "$tmp/dash1.json"
t "v1 receipt: dated from at, says read is untracked"    0 "delivered 120 min ago by an old poller" jq_ "$tmp/dash1.json" "[m['words'] for m in d['messages'] if m['to']=='old'][0]"
t "v1 receipt: sent age from the id, not stuck"          0 "(121, False)" jq_ "$tmp/dash1.json" "[(m['age_min'], m['stuck']) for m in d['messages'] if m['to']=='old'][0]"
t "unreachable store: exit 3, reachable false"           3 '"reachable": false' env RELAY_STORE="dir:$tmp/nope" "$PY" "$ROOT/bin/relay" dash --json

echo "== v3.1: the sender is told when a send fails"
SC=cccc3333-4444-5555-6666-777788889999
printf '{"pid":3,"sessionId":"%s","name":"s-c","agent":"beta"}' "$SC" > "$tmp/sess/3.json"
export CLAUDE_CODE_SESSION_ID="$SC"
t "send to a host that never had a poller: exit 4"       4 "NOT DELIVERED YET" R send hdead s-a "ping dead"
mid="$(R send hdead s-a "ping dead 2" 2>/dev/null | id_of)"
t "...receipt records the sender session"                0 "$SC" rc_of "$mid"
t "...no notice yet (just queued, under the threshold)"  0 "" sh -c "! grep -q failure '$tmp/store'/relay/inbox/h1/* 2>/dev/null"
RELAY_NOTIFY_AFTER=0 poll h1
t "poller on a live host queues a failure notice"        0 "relay delivery failure" sh -c "cat '$tmp/store'/relay/inbox/h1/*.json"
t "...and the original receipt is marked notified"       0 "notified" rc_of "$mid"
RELAY_NOTIFY_AFTER=0 poll h1
t "...the notice reaches the sender session"             0 "[relay delivery failure]" cat "$tmp/courier.log"
n1="$(grep -c 'delivery failure' "$tmp/courier.log")"
RELAY_NOTIFY_AFTER=0 poll h1
t "...once per message (a repeat poll adds none)"        0 "" test "$n1" = "$(grep -c 'delivery failure' "$tmp/courier.log")"
t "...one notice per failed message (two sends, two)"    0 "" test "$n1" = 2
t "...message is signed with session name + id"          0 "/s-c@h1 (session cccc33)" rc_of "$mid"
unset CLAUDE_CODE_SESSION_ID
t "no session id: no addressee, send stays exit 4"       4 "NOT DELIVERED YET" R send hdead s-a "anon"

echo "== reply: one command, exactly the sender's session"
cat > "$tmp/fullcourier.sh" <<'EOF2'
#!/usr/bin/env bash
printf '%s|%s\n###\n' "$1" "$2" >> "$COURIER_FULL"
printf '{"success":true,"msg_id":"cccc0000-2222","to":"%s"}\n' "$1"
EOF2
export COURIER_FULL="$tmp/courier-full.log"; : > "$COURIER_FULL"
SENDER=eeee5555-6666-7777-8888-999900001111
RELAY_HOST=h2 CLAUDE_CODE_SESSION_ID=$SENDER CLAUDE_PERSONA=gamma R send h1 s-a "question from west" > "$tmp/q.out" 2>&1
Q=$(id_of < "$tmp/q.out")
RELAY_DELIVER_CMD="bash $tmp/fullcourier.sh" poll h1
t "header carries reply-to host/sid8"                    0 "reply-to h2/eeee5555]" cat "$COURIER_FULL"
t "header carries the relay reply hint with the id"      0 "reply: relay reply $Q " cat "$COURIER_FULL"
t "bridge-path text (relay_text) has the same address"   0 "reply-to h2/eeee5555]" "$PY" -c "
import importlib.machinery as m, importlib.util as u, sys
l=m.SourceFileLoader('relay','$ROOT/bin/relay'); sp=u.spec_from_loader('relay',l); mod=u.module_from_spec(sp); l.exec_module(mod)
print(mod.relay_text({'id':'X','from':'f','sent_at':'t','text':'hi','from_sid':'$SENDER','from_host':'h2'}))"
before=$(ls "$tmp/store/relay/inbox/h2" 2>/dev/null | wc -l | tr -d ' ')
out="$(CLAUDE_CODE_SESSION_ID=$SA R reply "$Q" "the answer" 2>&1)"; RID=$(printf '%s\n' "$out" | id_of)
t "reply queues one message to the sender's host"        0 "queued $RID -> $SENDER@h2" echo "$out"
t "...addressed to the full sender sessionId, not *"     0 "$SENDER" jq_ "$tmp/store/relay/inbox/h2/$RID.json" "d['to']"
t "...exactly one new message queued"                    0 "" test "$(ls "$tmp/store/relay/inbox/h2" | wc -l | tr -d ' ')" = "$((before+1))"
t "...and nothing queued on the replier's own host"      0 "" test -z "$(ls "$tmp/store/relay/inbox/h1" 2>/dev/null)"
printf '{"pid":9,"sessionId":"%s","name":"west-notes","agent":"gamma"}' "$SENDER" > "$tmp/sess/9.json"
printf '{"pid":8,"sessionId":"ffff0000-1111-2222-3333-444455556666","name":"other","agent":"gamma"}' > "$tmp/sess/8.json"
RELAY_HOST=h2 poll h2
t "the reply resolves to the sender session, not others" 0 "west-notes" jq_ "$tmp/store/relay/receipts/$RID.json" "d['target']"
t "reply to an unknown id errors"                        1 "no message with id nope-0000" R reply nope-0000 "x"
n_after=$(find "$tmp/store/relay/inbox" -type f | wc -l | tr -d ' ')
R reply nope-0000 "x" >/dev/null 2>&1
t "...and sends nothing"                                 0 "" test "$n_after" = "$(find "$tmp/store/relay/inbox" -type f | wc -l | tr -d ' ')"
unset CLAUDE_CODE_SESSION_ID
ANON=$(R send h1 s-a "anon question" | id_of)
t "reply to a sender with no session id errors"          1 "nowhere to reply" R reply "$ANON" "x"
t "usage without text"                                   2 "usage: relay reply" R reply "$ANON"

echo "relay-v3: $pass passed, $fail failed"
[ "$fail" = 0 ]
