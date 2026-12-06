#!/usr/bin/env bash
# relay: READ with no reply is its own state ("read, no reply Nm"), not success.
# Credential-free: directory store, hand-written receipts with fixed epochs, no network.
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
tmp="$(mktemp -d /tmp/rstall.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store/relay/receipts" "$tmp/store/relay/heartbeat" "$tmp/sess" "$tmp/state"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_ASSUME_ALIVE=1 RELAY_HOST=h1
unset RELAY_CONFIG RELAY_ESCALATE_CONFIG
now=$("$PY" -c 'import time;print(time.time())')
# receipt ids must stay inside dash's 48 h window whenever this runs: stamp them from now, not a fixed date
S=$("$PY" -c "import time;print(time.strftime('%Y%m%dT%H', time.gmtime($now-7200)))")
# mk <id> <to> <read_age_min|none> [extra json fields]: a delivered(+read) receipt, from main-a/SIDA on h1
mk() {
  "$PY" - "$tmp/store/relay/receipts" "$now" "$@" <<'EOF'
import json, sys
d, now, mid, to, age = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
extra = json.loads(sys.argv[6]) if len(sys.argv) > 6 else {}
ev = [{"status": "queued", "at": "x", "epoch": now - 3600, "detail": ""},
      {"status": "delivered", "at": "x", "epoch": now - 3500, "detail": "", "via": "bridge"}]
status = "delivered"
if age != "none":
    ev.append({"status": "read", "at": "x", "epoch": now - float(age) * 60, "detail": "seen"})
    status = "read"
rec = {"id": mid, "to": to, "host": "h1", "status": status, "target": to, "at": "x", "events": ev,
       "from": "main-a", "from_sid": "SIDA", "from_host": "h1", "sent_epoch": now - 3600}
rec.update(extra)
json.dump(rec, open(f"{d}/{mid}.json", "w"))
EOF
}
mk ${S}0000-aaaaaa stalled 45
mk ${S}0100-bbbbbb fresh 5
mk ${S}0200-cccccc replied 45
# the reply: a later message from the target to the sender's session
mk ${S}3000-dddddd SIDA none '{"from":"claude/replied@h1 (session abc123)","from_host":"h1","sent_epoch":'"$("$PY" -c "print($now-1200)")"'}'
mk ${S}0300-eeeeee unread-one none

echo "== read, no reply"
t "status <id>: verdict names read, no reply"            0 "READ, NO REPLY" R status ${S}0000-aaaaaa
t "status <id>: shows the age in minutes"                0 "45 min" R status ${S}0000-aaaaaa
t "status list: flags the stalled read"                  0 "READ, NO REPLY 45m" R status
nt "status <id>: a fresh read is plain READ"             "NO REPLY" R status ${S}0100-bbbbbb
t "fresh read still says READ"                           0 "verdict: READ" R status ${S}0100-bbbbbb
nt "a read that got a reply is not flagged"              "NO REPLY" R status ${S}0200-cccccc
R dash --json > "$tmp/dash.json"
jq_() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$@"; }
t "dash: words say read, no reply 45m"                   0 "read, no reply 45 min" jq_ "$tmp/dash.json" "[m['words'] for m in d['messages'] if m['to']=='stalled'][0]"
t "dash: no_reply flag set"                              0 "True" jq_ "$tmp/dash.json" "[m['no_reply'] for m in d['messages'] if m['to']=='stalled'][0]"
t "dash: fresh read is not flagged"                      0 "False" jq_ "$tmp/dash.json" "[m['no_reply'] for m in d['messages'] if m['to']=='fresh'][0]"
t "dash: replied read is not flagged"                    0 "False" jq_ "$tmp/dash.json" "[m['no_reply'] for m in d['messages'] if m['to']=='replied'][0]"
t "dash: READ stays a fact (status field unchanged)"     0 "read" jq_ "$tmp/dash.json" "[m['status'] for m in d['messages'] if m['to']=='stalled'][0]"
t "dash: summary counts them"                            0 "1 read, no reply" jq_ "$tmp/dash.json" "d['summary']"
t "dash text: line carries the words"                    0 "read, no reply 45 min" R dash

echo "== threshold is configurable (config key read_no_reply_min)"
printf '{"read_no_reply_min":60}' > "$tmp/c.json"
t "60 min threshold: 45 min read is plain"               0 "False" env RELAY_CONFIG="$tmp/c.json" "$PY" -c "
import json,subprocess,sys
d=json.loads(subprocess.check_output([sys.executable,'$ROOT/bin/relay','dash','--json']))
print([m['no_reply'] for m in d['messages'] if m['to']=='stalled'][0])"
printf '{"read_no_reply_min":3}' > "$tmp/c.json"
t "3 min threshold: 5 min read is flagged"               0 "True" env RELAY_CONFIG="$tmp/c.json" "$PY" -c "
import json,subprocess,sys
d=json.loads(subprocess.check_output([sys.executable,'$ROOT/bin/relay','dash','--json']))
print([m['no_reply'] for m in d['messages'] if m['to']=='fresh'][0])"
printf '{"read_no_reply_min":"soon"}' > "$tmp/c.json"
t "bad threshold type is a loud config error"            1 "bad config" env RELAY_CONFIG="$tmp/c.json" "$PY" "$ROOT/bin/relay" dash

echo; echo "passed $pass, failed $fail"; [ "$fail" = 0 ]
