#!/usr/bin/env bash
# relay re-route: a message with no live target after 300 s goes to the ONE live session of the SAME persona in the
# dead target's cwd (never a guess); a delivered-but-unread message whose target died never re-routes, it goes to
# the fallback. Never another persona; with no single candidate, to the config "undeliverable_cmd" fallback.
# Every message is written in full to <state>/deadletter before TTL removal or hand-off. Credential-free: directory store, fake registry with real/dead pids,
# fake courier, fake fallback command.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R() { "$PY" "$ROOT/bin/relay" "$@"; }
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
tmp="$(mktemp -d /tmp/rreroute.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store/relay/inbox/testhost" "$tmp/store/relay/receipts" "$tmp/sess" "$tmp/state" "$tmp/fb"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_HOST=testhost RELAY_PROJECTS_DIR="$tmp/proj"
export RELAY_PERSONA_CACHE="$tmp/pcache/personas.json" RELAY_CONFIG="$tmp/cfg.json" FB_DIR="$tmp/fb" COURIER_LOG="$tmp/courier.log"
cat > "$tmp/fb.sh" <<'EOF'
#!/usr/bin/env bash
n=$(ls "$FB_DIR" | wc -l); cat > "$FB_DIR/call-$((n+1)).json"
exit "${FB_EXIT:-0}"
EOF
cat > "$tmp/courier.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"aaaabbbb-0000","to":"%s"}\n' "$1"
EOF
cat > "$tmp/badcourier.sh" <<'EOF'
#!/usr/bin/env bash
echo "SendMessage is not available"
EOF
export RELAY_DELIVER_CMD="bash $tmp/courier.sh"
printf '{"personas":["alpha","beta"],"undeliverable_cmd":["bash","%s/fb.sh"]}' "$tmp" > "$tmp/cfg.json"
printf '{"personas":["alpha","beta"]}' > "$tmp/cfg-nofb.json"
LIVE=$$; DEAD=99999999
sess() { # file sid name agent pid startedAt [cwd]
  printf '{"pid":%s,"sessionId":"%s","name":"%s","agent":"%s","startedAt":%s,"status":"idle","cwd":"%s"}' "$5" "$2" "$3" "$4" "$6" "${7:-/w/a}" > "$tmp/sess/$1.json"; }
# a re-route needs EXACTLY ONE live same-persona session in the dead target's cwd (/w/a); alpha-old is elsewhere
sess 1 aaaa1111-0000 alpha-old alpha $LIVE 100 /w/other
sess 2 aaaa2222-0000 alpha-new alpha $LIVE 200
sess 3 bbbb1111-0000 beta-one   beta  $LIVE 300 /w/a
sess 4 aaaa3333-0000 alpha-dead alpha $DEAD 50      # registry still names it; its pid is gone
sess 5 cccc1111-0000 sender-s   alpha $LIVE 400     # the sender: never a re-route target for its own message
# put <id> <to> <age_s> [extra json]: a queued message from sender-s on testhost, <age_s> old
put() {
  "$PY" - "$tmp/store/relay/inbox/testhost" "$@" <<'EOF'
import json, sys, time
d, mid, to, age = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
m = {"id": mid, "to": to, "host": "testhost", "text": "please look at X " + "y" * 300, "from": "sender-s", "from_sid": "cccc1111-0000",
     "from_host": "senderhost", "sent_at": "x", "sent_epoch": time.time() - age}
if len(sys.argv) > 5: m.update(json.loads(sys.argv[5]))
json.dump(m, open(f"{d}/{mid}.json", "w"))
import os
_p = os.path.join(os.environ["RELAY_STATE_DIR"], "first-seen.json")   # this poller first saw it `age` s ago
try: _fs = json.load(open(_p))
except Exception: _fs = {}
_fs[mid] = time.time() - age
os.makedirs(os.path.dirname(_p), exist_ok=True); json.dump(_fs, open(_p, "w"))
EOF
}
jq_() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$@"; }
rcpt() { echo "$tmp/store/relay/receipts/$1.json"; }
queued() { [ -e "$tmp/store/relay/inbox/testhost/$1.json" ] && echo queued || echo gone; }
P() { R poll --once >/dev/null 2>&1; }
nfb() { ls "$tmp/fb" | wc -l | tr -d ' '; }
has_rcpt() { [ -e "$(rcpt "$1")" ] && echo True || echo False; }

echo "== no-target after 300 s: dead session id -> newest live session of the same persona"
: > "$COURIER_LOG"
put 20261116T000001-aaaa01 aaaa3333 400
put 20261116T000002-aaaa02 aaaa3333 100
P
t "dead sid, 400 s old: delivered to the one live alpha in its cwd"   0 "alpha-new"  jq_ "$(rcpt 20261116T000001-aaaa01)" "d['target']"
t "receipt records a rerouted event"                          0 "rerouted"   jq_ "$(rcpt 20261116T000001-aaaa01)" "[e['status'] for e in d['events']]"
t "rerouted event names the new target"                       0 "alpha-new"  jq_ "$(rcpt 20261116T000001-aaaa01)" "[e for e in d['events'] if e['status']=='rerouted'][0]['rerouted_to']"
t "then delivered (courier)"                                  0 "delivered"  jq_ "$(rcpt 20261116T000001-aaaa01)" "d['status']"
t "courier got alpha-new, not the sender or a beta"           0 "alpha-new"  head -1 "$COURIER_LOG"
t "re-routed text carries a header naming the original to"    0 "aaaa3333"   cat "$COURIER_LOG"
t "left the inbox"                                            0 "gone"       queued 20261116T000001-aaaa01
t "the sender is told (notice queued for its host)"           0 "rerouted"   cat "$tmp"/store/relay/inbox/senderhost/*.json
t "a 100 s old message is not touched yet"                    0 "queued"     queued 20261116T000002-aaaa02
t "...and its receipt is still no-target"                     0 "no-target"  jq_ "$(rcpt 20261116T000002-aaaa02)" "d['status']"
t "no fallback call for a routed message"                     0 "0"          nfb
rm -f "$tmp/store/relay/inbox/testhost/20261116T000002-aaaa02.json"

echo "== never cross-persona; persona unknown or with no live session -> fallback"
: > "$COURIER_LOG"; rm -f "$tmp/sess/2.json" "$tmp/sess/1.json" "$tmp/sess/5.json"   # no live alpha left
put 20261116T000003-bbbb01 aaaa3333 400                       # persona alpha, none live (beta-one IS live)
put 20261116T000004-bbbb02 deadbeef-9999 400                  # persona unknowable
put 20261116T000005-bbbb03 alpha 400                          # persona name, no live session
P
t "alpha message did not go to beta-one"                      0 "0"          bash -c "grep -c beta-one '$COURIER_LOG' || true"
t "known-persona dead target -> fallback receipt"             0 "fallback"   jq_ "$(rcpt 20261116T000003-bbbb01)" "d['status']"
t "unknown persona -> fallback, not guessed"                  0 "fallback"   jq_ "$(rcpt 20261116T000004-bbbb02)" "d['status']"
t "persona name with no live session -> fallback"             0 "fallback"   jq_ "$(rcpt 20261116T000005-bbbb03)" "d['status']"
t "three fallback calls"                                      0 "3"          nfb
t "fallback stdin is the message as JSON (id)"                0 "20261116T000003-bbbb01" bash -c "cat '$tmp'/fb/*.json"
t "fallback stdin carries persona alpha"                      0 '"persona": "alpha"' bash -c "cat '$tmp'/fb/*.json"
t "fallback stdin carries from and text"                      0 "please look at X" bash -c "cat '$tmp'/fb/*.json"
t "fallback stdin carries a reason and kind"                  0 '"kind": "no-target"' bash -c "cat '$tmp'/fb/*.json"
t "handed-off message left the inbox"                         0 "gone"       queued 20261116T000003-bbbb01
t "a handed-off message is not delivered to anyone"           0 "0"          bash -c "wc -l < '$COURIER_LOG' | tr -d ' '"
t "sender is told of the fallback"                            0 "undeliverable" bash -c "cat '$tmp'/store/relay/inbox/senderhost/*.json"
P
t "no second fallback call on the next poll"                  0 "3"          nfb

echo "== fallback absent or failing never loses the message"
rm -f "$tmp"/fb/*.json "$tmp"/store/relay/inbox/senderhost/*.json
put 20261116T000006-cccc01 deadbeef-9999 400
RELAY_CONFIG="$tmp/cfg-nofb.json" P
t "no undeliverable_cmd: stays queued (old behaviour)"        0 "queued"     queued 20261116T000006-cccc01
t "...receipt still no-target"                                0 "no-target"  jq_ "$(rcpt 20261116T000006-cccc01)" "d['status']"
t "...and a log line says why"                                0 "undeliverable_cmd" cat "$tmp/state/relay.log"
FB_EXIT=7 P
t "failing fallback: message stays queued"                    0 "queued"     queued 20261116T000006-cccc01
t "failing fallback: exit status logged"                      0 "exit 7"     cat "$tmp/state/relay.log"
FB_EXIT=7 P
t "failing fallback is not hammered every poll"               0 "1"          nfb
RELAY_TTL=300 FB_EXIT=7 P
t "TTL after a failed fallback: expired with the reason"      0 "expired"    jq_ "$(rcpt 20261116T000006-cccc01)" "d['status']"
t "...detail says the fallback failed"                        0 "fallback"   jq_ "$(rcpt 20261116T000006-cccc01)" "d['detail']"
sess 1 aaaa1111-0000 alpha-old alpha $LIVE 100 /w/other; sess 2 aaaa2222-0000 alpha-new alpha $LIVE 200
sess 7 aaaa7777-0000 alpha-twin alpha $LIVE 250          # a second alpha in /w/a: ambiguous
rm -f "$tmp"/fb/*.json
put 20261116T000008-cccc03 alpha 600                          # two live alpha: ambiguous; past TTL
RELAY_TTL=500 P
t "TTL-expired ambiguous message goes to the fallback"        0 "fallback"   jq_ "$(rcpt 20261116T000008-cccc03)" "d['status']"
t "...kind is ttl-expired"                                    0 '"kind": "ttl-expired"' bash -c "cat '$tmp'/fb/*.json"
rm -f "$tmp/sess/7.json"

echo "== courier failure goes to the fallback"
rm -f "$tmp"/fb/*.json
put 20261116T000009-dddd01 alpha-new 10
RELAY_DELIVER_CMD="bash $tmp/badcourier.sh" P
t "courier failed -> fallback receipt"                        0 "fallback"   jq_ "$(rcpt 20261116T000009-dddd01)" "d['status']"
t "...kind courier-failed"                                    0 '"kind": "courier-failed"' bash -c "cat '$tmp'/fb/*.json"
put 20261116T000010-dddd02 alpha-new 10
RELAY_CONFIG="$tmp/cfg-nofb.json" RELAY_DELIVER_CMD="bash $tmp/badcourier.sh" P
t "courier failed, no fallback cmd: failed as before"         0 "failed"     jq_ "$(rcpt 20261116T000010-dddd02)" "d['status']"

echo "== a failure notice is never itself re-routed or handed off"
rm -f "$tmp"/fb/*.json
put 20261116T000011-eeee01 deadbeef-9999 400 '{"notice":1}'
P
t "notice: no fallback call"                                  0 "0"          nfb
rm -f "$tmp/store/relay/inbox/testhost/20261116T000011-eeee01.json"

echo "== unread: delivered to a session that is gone"
awaiting() { # id sid name delivered_age_s [rerouted_from]
  "$PY" - "$tmp/state/awaiting.json" "$@" <<'EOF'
import json, sys, time
f, mid, sid, name, age = sys.argv[1:6]
try: a = json.load(open(f))
except Exception: a = {}
msg = {"id": mid, "to": name, "host": "testhost", "text": "monitoring", "from": "sender-s", "from_sid": "cccc1111-0000",
       "from_host": "senderhost", "sent_epoch": time.time() - 900}
if len(sys.argv) > 6: msg["rerouted_from"] = sys.argv[6]
a[mid] = {"sid": sid, "name": name, "delivered": time.time() - float(age), "offset": 0, "msg": msg}
json.dump(a, open(f, "w"))
EOF
}
rm -f "$tmp"/fb/*.json "$tmp"/store/relay/inbox/senderhost/*.json "$tmp/state/awaiting.json"; : > "$COURIER_LOG"
awaiting 20261116T000020-ffff01 aaaa3333-0000 alpha-dead 400
awaiting 20261116T000021-ffff02 aaaa2222-0000 alpha-new 400        # live (busy / slow): left alone
awaiting 20261116T000022-ffff03 aaaa3333-0000 alpha-dead 100       # dead but under 300 s
P
t "dead target, 400 s unread: fallback, NEVER a sibling"        0 "fallback" jq_ "$(rcpt 20261116T000020-ffff01)" "d['status']"
t "...no re-route event"                                        0 "False" jq_ "$(rcpt 20261116T000020-ffff01)" "'rerouted' in [e['status'] for e in d['events']]"
t "...nothing delivered to a live alpha"                        0 "0" bash -c "wc -l < '$COURIER_LOG' | tr -d ' '"
t "...kind unread-target-gone, with a deadletter_path"          0 '"kind": "unread-target-gone"' bash -c "cat '$tmp'/fb/*.json"
t "live target, 400 s unread: untouched"                        0 "False" has_rcpt 20261116T000021-ffff02
t "dead target under 300 s: untouched yet"                      0 "False" has_rcpt 20261116T000022-ffff03
t "one fallback call (the dead one only)"                       0 "1"     nfb
t "awaiting keeps the live one and the young one"               0 "True"  jq_ "$tmp/state/awaiting.json" "'20261116T000021-ffff02' in d and '20261116T000022-ffff03' in d"
echo "== a message that was already re-routed once goes to the fallback too"
awaiting 20261116T000023-ffff04 aaaa3333-0000 alpha-dead 400 aaaa3333
: > "$COURIER_LOG"; P
t "already rerouted once, target dead again: fallback"          0 "fallback" jq_ "$(rcpt 20261116T000023-ffff04)" "d['status']"
t "...not delivered to another session"                         0 "0" bash -c "wc -l < '$COURIER_LOG' | tr -d ' '"
rm -f "$tmp/sess/1.json" "$tmp/sess/2.json"                     # now no live alpha at all
awaiting 20261116T000024-ffff05 aaaa3333-0000 alpha-dead 400
rm -f "$tmp"/fb/*.json; P
t "dead target, no live same-persona session: fallback"         0 "fallback" jq_ "$(rcpt 20261116T000024-ffff05)" "d['status']"
t "...kind unread-target-gone"                                  0 '"kind": "unread-target-gone"' bash -c "cat '$tmp'/fb/*.json"

echo "== persona cache: the registry holds only live sessions, so the poller remembers personas"
rm -f "$tmp"/fb/*.json "$tmp"/store/relay/inbox/senderhost/*.json; : > "$COURIER_LOG"
sess 1 aaaa1111-0000 alpha-old alpha $LIVE 100 /w/other; sess 2 aaaa2222-0000 alpha-new alpha $LIVE 200
sess 6 dddd1111-0000 alpha-x alpha $LIVE 10
P
t "...and records the cwd"                                     0 "/w/a" jq_ "$tmp/pcache/personas.json" "d['dddd1111-0000']['cwd']"
t "a live poll writes the cache (outside the state dir)"        0 "alpha"  jq_ "$tmp/pcache/personas.json" "d['dddd1111-0000']['persona']"
t "...with name, host and last_seen"                            0 "('alpha-x', 'testhost', True)" jq_ "$tmp/pcache/personas.json" "d['dddd1111-0000']['name'], d['dddd1111-0000']['host'], d['dddd1111-0000']['last_seen'] > 0"
t "the state dir has no cache file"                             0 "0"  bash -c "ls '$tmp/state' | grep -c personas || true"
rm -f "$tmp/sess/6.json"                                        # the session ends: Claude Code deletes its record
rm -f "$tmp/sess/4.json"                                        # (and the stale-record fixture, so only the cache can answer)
put 20261116T000030-gggg01 dddd1111 400
P
t "(a) dead sid seen live earlier: re-routed to a same-persona sibling" 0 "alpha-new" jq_ "$(rcpt 20261116T000030-gggg01)" "d['target']"
t "(a) ...not the fallback"                                     0 "0"  nfb
put 20261116T000031-gggg02 eeee9999 400
P
t "(b) dead sid never seen: fallback, no guess"                 0 "fallback" jq_ "$(rcpt 20261116T000031-gggg02)" "d['status']"
"$PY" - "$tmp/pcache/personas.json" <<'EOF'
import json, sys, time
f = sys.argv[1]; d = json.load(open(f))
d["old-sid"] = {"persona": "alpha", "name": "gone", "host": "testhost", "last_seen": time.time() - 8 * 86400}
d["fresh-sid"] = {"persona": "alpha", "name": "recent", "host": "testhost", "last_seen": time.time() - 6 * 86400}
json.dump(d, open(f, "w"))
EOF
P
t "(c) entries older than 7 d are pruned"                       0 "False" jq_ "$tmp/pcache/personas.json" "'old-sid' in d"
t "(c) younger entries are kept"                                0 "True"  jq_ "$tmp/pcache/personas.json" "'fresh-sid' in d"

echo "== re-route never guesses (REVIEW B3): exactly one live same-persona session in the same cwd, else fallback"
rm -f "$tmp"/fb/*.json "$tmp"/store/relay/inbox/senderhost/*.json; : > "$COURIER_LOG"
sess 7 aaaa7777-0000 alpha-twin alpha $LIVE 250          # alpha-new and alpha-twin both in /w/a
put 20261116T000040-hhhh01 aaaa3333 400
P
t "two live alphas in the target's cwd: fallback, not newest-wins" 0 "fallback" jq_ "$(rcpt 20261116T000040-hhhh01)" "d['status']"
t "...nothing delivered"                                      0 "0" bash -c "wc -l < '$COURIER_LOG' | tr -d ' '"
rm -f "$tmp/sess/7.json" "$tmp/sess/2.json"             # only alpha-old (cwd /w/other) is left
put 20261116T000041-hhhh02 aaaa3333 400
P
t "no live alpha in the target's cwd: fallback"               0 "fallback" jq_ "$(rcpt 20261116T000041-hhhh02)" "d['status']"
t "...alpha-old (other cwd) got nothing"                      0 "0" bash -c "wc -l < '$COURIER_LOG' | tr -d ' '"
sess 2 aaaa2222-0000 alpha-new alpha $LIVE 200
sess 8 aaaa8888-0000 alpha-nocwd alpha $DEAD 20
"$PY" - "$tmp/sess/8.json" <<'EOF'
import json, sys
f = sys.argv[1]; d = json.load(open(f)); d.pop("cwd"); json.dump(d, open(f, "w"))
EOF
put 20261116T000042-hhhh03 aaaa8888 400
P
t "dead target with no recorded cwd: fallback, no guess"      0 "fallback" jq_ "$(rcpt 20261116T000042-hhhh03)" "d['status']"
rm -f "$tmp/sess/8.json"

echo "== read detection (REVIEW B2): the relay header of a delivered message, nothing else"
FM() { "$PY" - "$ROOT" "$@" <<'EOF'
import json, os, sys, tempfile
sys.path.insert(0, os.path.join(sys.argv[1], "bin"))
from relaylib import session_inbox
mid, entry = "20261116T142030-36b121", json.loads(sys.argv[2])
hdr = "[relay from x@h via R2, sent now, id %s, reply-to h/aaaa]\nreply: relay reply %s \"<t>\"\nbody" % (mid, mid)
def sub(o):
    if isinstance(o, str): return o.replace("@HDR@", hdr).replace("@ID@", mid)
    if isinstance(o, list): return [sub(x) for x in o]
    if isinstance(o, dict): return {k: sub(v) for k, v in o.items()}
    return o
fd, p = tempfile.mkstemp(); os.write(fd, (json.dumps(sub(entry)) + "\n").encode()); os.close(fd)
print("HIT" if session_inbox.find_marker(p, mid, 0)[0] else "MISS"); os.unlink(p)
EOF
}
t "user turn (string content, Claude's peer prefix)"          0 "HIT"  FM '{"type":"user","timestamp":"t","message":{"role":"user","content":"Another Claude session sent a message:\n@HDR@"}}'
t "user turn (string content, bare header)"                   0 "HIT"  FM '{"type":"user","timestamp":"t","message":{"content":"@HDR@"}}'
t "user turn (text blocks)"                                   0 "HIT"  FM '{"type":"user","timestamp":"t","message":{"content":[{"type":"text","text":"@HDR@"}]}}'
t "mid-turn absorbed: queued_command attachment"              0 "HIT"  FM '{"type":"attachment","timestamp":"t","attachment":{"type":"queued_command","prompt":"@HDR@"}}'
t "queued_command, wrapper line then header (real shape)"     0 "HIT"  FM '{"type":"attachment","timestamp":"t","attachment":{"type":"queued_command","prompt":"<cross-session-message from=\"uds:/tmp/cc-socks/56083.sock\" from-name=\"state-1e\" from-mode=\"prompting\">\n@HDR@\n</cross-session-message>"}}'
t "user turn, wrapper line then header"                       0 "HIT"  FM '{"type":"user","timestamp":"t","message":{"content":"<cross-session-message from=\"uds:/tmp/cc-socks/56083.sock\" from-name=\"state-1e\" from-mode=\"prompting\">\n@HDR@"}}'
t "wrapper line then a non-relay line containing the id"      0 "MISS" FM '{"type":"attachment","attachment":{"type":"queued_command","prompt":"<cross-session-message from=\"uds:/tmp/cc-socks/56083.sock\" from-name=\"state-1e\" from-mode=\"prompting\">\nnote: see @ID@ in the log"}}'
t "wrapper tag text mid-body, header not first"               0 "MISS" FM '{"type":"user","message":{"content":"hello\n<cross-session-message from=\"uds:/tmp/cc-socks/56083.sock\" from-name=\"state-1e\" from-mode=\"prompting\">\n@HDR@"}}'
t "wrapper line with trailing junk is not a wrapper"          0 "MISS" FM '{"type":"user","message":{"content":"<cross-session-message> x\n@HDR@"}}'
t "tool_result quoting the id (a session tailing relay.log)"  0 "MISS" FM '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u","content":"14:20 @ID@ delivered to=x\n[relay from x id @ID@]"}]}}'
t "tool_result whose text starts with the header"             0 "MISS" FM '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u","content":"@HDR@"}]}}'
t "user turn that only quotes the id in a later line"         0 "MISS" FM '{"type":"user","message":{"content":"look at this log\n20261119 @ID@ read"}}'
t "queue-operation enqueue is not consumption"                0 "MISS" FM '{"type":"queue-operation","operation":"enqueue","content":"@HDR@"}'
t "assistant text quoting the header"                         0 "MISS" FM '{"type":"assistant","message":{"content":[{"type":"text","text":"@HDR@"}]}}'
t "a sidechain entry is not the session's"                    0 "MISS" FM '{"type":"user","isSidechain":true,"message":{"content":"@HDR@"}}'
t "an attachment of another type"                             0 "MISS" FM '{"type":"attachment","attachment":{"type":"hook_success","prompt":"@HDR@"}}'

echo "== unread: read detection decides; a dead target never gets a sibling re-route (REVIEW B2)"
rm -f "$tmp"/fb/*.json "$tmp"/store/relay/inbox/senderhost/*.json "$tmp/state/awaiting.json"; : > "$COURIER_LOG"
mkdir -p "$tmp/proj/x"
printf '%s\n' '{"type":"attachment","timestamp":"2026-11-16T21:21:04Z","attachment":{"type":"queued_command","prompt":"[relay from x@h via R2, sent n, id 20261116T000050-iiii01, reply-to h/aa]\nbody"}}' > "$tmp/proj/x/aaaa3333-0000.jsonl"
awaiting 20261116T000050-iiii01 aaaa3333-0000 alpha-dead 400      # absorbed mid-turn, then the session died
printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"u","content":"x 20261116T000051-iiii02 delivered"}]}}' > "$tmp/proj/x/aaaa9999-0000.jsonl"
sess 9 aaaa9999-0000 alpha-tail alpha $DEAD 30
awaiting 20261116T000051-iiii02 aaaa9999-0000 alpha-tail 400     # only a tool_result mentions it: still unread
P
t "absorbed mid-turn then target died: read, no fallback"   0 "read" jq_ "$(rcpt 20261116T000050-iiii01)" "d['status']"
t "...nothing re-delivered for it"                            0 "False" bash -c "grep -q 20261116T000050-iiii01 '$COURIER_LOG' && echo True || echo False"
t "tool_result mention is not a read: dead target -> fallback" 0 "fallback" jq_ "$(rcpt 20261116T000051-iiii02)" "d['status']"
awaiting 20261116T000052-iiii03 aaaa2222-0000 alpha-new 400      # live target, unread, never moved
P
t "live target, unread 400 s: no receipt, still watched"      0 "True" bash -c "[ ! -e '$(rcpt 20261116T000052-iiii03)' ] && grep -q 20261116T000052-iiii03 '$tmp/state/awaiting.json' && echo True"
rm -f "$tmp/sess/9.json" "$tmp/proj/x/"*.jsonl "$tmp/state/awaiting.json"

echo "== dead letter (REVIEW M1): the full message is on disk before it is removed or handed off"
DL="$tmp/state/deadletter"
rm -rf "$DL" "$tmp"/fb/*.json; : > "$COURIER_LOG"
rm -f "$tmp/sess/2.json" "$tmp/sess/1.json"                       # no live alpha: fallback path
put 20261116T000060-jjjj01 aaaa3333 400
P
t "fallback: a dead letter file exists under <state>/deadletter" 0 "True" bash -c "[ -s '$DL/20261116T000060-jjjj01.json' ] && echo True"
t "...holds the full text"                                    0 "please look at X yyy" bash -c "cat '$DL/20261116T000060-jjjj01.json'"
t "...and the full untruncated message length"                0 "True" jq_ "$DL/20261116T000060-jjjj01.json" "len(d['message']['text']) > 300"
t "undeliverable_cmd JSON carries deadletter_path"            0 "$DL/20261116T000060-jjjj01.json" jq_ "$tmp/fb/call-1.json" "d['deadletter_path']"
t "fallback exit 0 still leaves the dead letter"              0 "True" bash -c "[ -s '$DL/20261116T000060-jjjj01.json' ] && echo True"
t "...and the receipt is fallback"                            0 "fallback" jq_ "$(rcpt 20261116T000060-jjjj01)" "d['status']"
rm -f "$tmp"/fb/*.json
put 20261116T000061-jjjj02 deadbeef-9999 400
FB_EXIT=7 P
t "failing fallback: dead letter written before the attempt"  0 "True" bash -c "[ -s '$DL/20261116T000061-jjjj02.json' ] && echo True"
t "...message still queued"                                   0 "queued" queued 20261116T000061-jjjj02
RELAY_TTL=300 FB_EXIT=7 P
t "TTL after failed fallback: expired, dead letter remains"   0 "True" bash -c "[ -s '$DL/20261116T000061-jjjj02.json' ] && echo True"
t "...gone from the inbox"                                    0 "gone" queued 20261116T000061-jjjj02
put 20261116T000062-jjjj03 deadbeef-9999 600
RELAY_CONFIG="$tmp/cfg-nofb.json" RELAY_TTL=500 P
t "TTL with no undeliverable_cmd: dead letter written first"  0 "True" bash -c "[ -s '$DL/20261116T000062-jjjj03.json' ] && echo True"
t "...receipt expired, message removed"                       0 "expired" jq_ "$(rcpt 20261116T000062-jjjj03)" "d['status']"
put 20261116T000063-jjjj04 deadbeef-9999 600 '{"notice":1}'
RELAY_TTL=500 P
t "an expiring notice is kept as a dead letter too"           0 "True" bash -c "[ -s '$DL/20261116T000063-jjjj04.json' ] && echo True"
rm -rf "$tmp/dl2"
put 20261116T000064-jjjj05 deadbeef-9999 400
RELAY_DEADLETTER_DIR="$tmp/dl2" P
t "RELAY_DEADLETTER_DIR sets the directory"                   0 "True" bash -c "[ -s '$tmp/dl2/20261116T000064-jjjj05.json' ] && echo True"
t "...and deadletter_path points there"                       0 "$tmp/dl2/20261116T000064-jjjj05.json" bash -c "cat '$tmp'/fb/*.json"
rm -f "$tmp/store/relay/inbox/testhost/"*.json "$tmp"/fb/*.json
touch "$tmp/notadir"; put 20261116T000065-jjjj06 deadbeef-9999 600
RELAY_DEADLETTER_DIR="$tmp/notadir/x" RELAY_TTL=500 P
t "dead letter unwritable: TTL does NOT remove the message"   0 "queued" queued 20261116T000065-jjjj06
t "...and the fallback command is not run"                    0 "0" nfb
t "nothing under the dead letter dir was deleted"             0 "True" bash -c "n=\$(ls '$DL' | wc -l); [ \$n -ge 4 ] && echo True"

echo
echo "relay-reroute: $pass passed, $fail failed"
[ "$fail" = 0 ]
