#!/usr/bin/env bash
# relay: a READ message whose target session is on a permission prompt, or busy with no progress, is STALLED.
# Derived from the session registry (<sessions>/<pid>.json status, statusUpdatedAt) plus receipts. No network.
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
tmp="$(mktemp -d /tmp/rstalled.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store/relay/receipts" "$tmp/store/relay/heartbeat" "$tmp/sess" "$tmp/state"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_ASSUME_ALIVE=1 RELAY_HOST=h1
unset RELAY_CONFIG RELAY_ESCALATE_CONFIG
now=$("$PY" -c 'import time;print(time.time())')
# receipt ids must stay inside dash's 48 h window whenever this runs: stamp them from now, not a fixed date
S=$("$PY" -c "import time;print(time.strftime('%Y%m%dT%H', time.gmtime($now-7200)))")
# sess <pid> <name> <status> <status_age_min> [extra json]: a registry record
sess() {
  "$PY" - "$tmp/sess" "$now" "$@" <<'EOF'
import json, sys
d, now, pid, name, status, age = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], float(sys.argv[6])
extra = json.loads(sys.argv[7]) if len(sys.argv) > 7 else {}
rec = {"pid": int(pid), "sessionId": f"sid-{name}", "name": name, "status": status,
       "statusUpdatedAt": int((now - age * 60) * 1000), "updatedAt": int((now - age * 60) * 1000)}
rec.update(extra)
json.dump(rec, open(f"{d}/{pid}.json", "w"))
EOF
}
# mk <id> <to> <read_age_min> [extra]: a read receipt from main-a/SIDA on h1
mk() {
  "$PY" - "$tmp/store/relay/receipts" "$now" "$@" <<'EOF'
import json, sys
d, now, mid, to, age = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4], float(sys.argv[5])
extra = json.loads(sys.argv[6]) if len(sys.argv) > 6 else {}
ev = [{"status": "queued", "at": "x", "epoch": now - 3600, "detail": ""},
      {"status": "delivered", "at": "x", "epoch": now - 3500, "detail": "", "via": "bridge"},
      {"status": "read", "at": "x", "epoch": now - age * 60, "detail": "seen"}]
rec = {"id": mid, "to": to, "host": "h1", "status": "read", "target": to, "at": "x", "events": ev,
       "from": "main-a", "from_sid": "SIDA", "from_host": "h1", "sent_epoch": now - 3600}
rec.update(extra)
json.dump(rec, open(f"{d}/{mid}.json", "w"))
EOF
}
sess 101 prompted waiting 10 '{"waitingFor":"permission: Bash"}'
sess 102 busy-old busy 45
sess 103 busy-new busy 3
sess 104 idle-one idle 45
sess 105 promptish needs-input 8
sess 108 busy-working busy 45
mkdir -p "$tmp/proj/x"; echo '{}' > "$tmp/proj/x/sid-busy-working.jsonl"   # transcript written just now: the turn is progressing
export RELAY_PROJECTS_DIR="$tmp/proj"
sess 107 elsewhere waiting 10 '{"waitingFor":"permission"}'
mk ${S}0000-aaaaaa prompted 10
mk ${S}0100-bbbbbb busy-old 45
mk ${S}0200-cccccc busy-new 5
mk ${S}0300-dddddd idle-one 45
mk ${S}0400-eeeeee promptish 8
mk ${S}0450-444444 busy-working 45
mk ${S}0500-ffffff nosuch 45
mk ${S}0600-111111 elsewhere 10 '{"host":"h2"}'
mk ${S}0700-222222 replied-p 10
sess 106 replied-p waiting 10
mk ${S}3000-333333 SIDA 0 '{"from":"claude/replied-p@h1 (session abc123)","from_host":"h1","sent_epoch":'"$("$PY" -c "print($now-120)")"'}'

echo "== stalled: permission prompt"
t "status <id>: verdict names STALLED + reason"     0 "STALLED" R status ${S}0000-aaaaaa
t "status <id>: reason says permission prompt"      0 "permission prompt" R status ${S}0000-aaaaaa
t "status list: flags STALLED"                      0 "STALLED" R status
t "a needs-input status counts as a prompt"         0 "STALLED" R status ${S}0400-eeeeee
R dash --json > "$tmp/dash.json"
jq_() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))" "$@"; }
t "dash: words say STALLED + permission prompt"     0 "STALLED" jq_ "$tmp/dash.json" "[m['words'] for m in d['messages'] if m['to']=='prompted'][0]"
t "dash: stalled field carries the reason"          0 "permission prompt" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='prompted'][0]"
t "dash: READ stays a fact (status unchanged)"      0 "read" jq_ "$tmp/dash.json" "[m['status'] for m in d['messages'] if m['to']=='prompted'][0]"
t "dash: summary counts stalled"                    0 "stalled" jq_ "$tmp/dash.json" "d['summary']"
t "dash: stalled counts as stuck (sorts first)"     0 "True" jq_ "$tmp/dash.json" "[m['stuck'] for m in d['messages'] if m['to']=='prompted'][0]"

echo "== stalled: busy with no progress"
t "busy 45 min, no status change: STALLED"          0 "no progress" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='busy-old'][0]"
t "busy 45 min but transcript written just now: not stalled" 0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='busy-working'][0]"
t "busy 3 min: not stalled"                         0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='busy-new'][0]"

echo "== not stalled"
t "idle target: not stalled (read, no reply instead)" 0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='idle-one'][0]"
t "idle target still says read, no reply"           0 "read, no reply" jq_ "$tmp/dash.json" "[m['words'] for m in d['messages'] if m['to']=='idle-one'][0]"
t "no such session: not stalled (unknown, not a guess)" 0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='nosuch'][0]"
t "other host: registry unreadable, not stalled"    0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='elsewhere'][0]"
t "replied on a prompt: not stalled"                0 "None" jq_ "$tmp/dash.json" "[m['stalled'] for m in d['messages'] if m['to']=='replied-p'][0]"
nt "status <id>: idle verdict has no STALLED"       "STALLED" R status ${S}0300-dddddd

echo "== threshold config stalled_busy_min"
printf '{"stalled_busy_min":2}' > "$tmp/c.json"
t "2 min threshold: busy 3 min is stalled"          0 "no progress" env RELAY_CONFIG="$tmp/c.json" "$PY" -c "
import json,subprocess,sys
d=json.loads(subprocess.check_output([sys.executable,'$ROOT/bin/relay','dash','--json']))
print([m['stalled'] for m in d['messages'] if m['to']=='busy-new'][0])"
printf '{"stalled_busy_min":"soon"}' > "$tmp/c.json"
t "bad threshold type is a loud config error"       1 "bad config" env RELAY_CONFIG="$tmp/c.json" "$PY" "$ROOT/bin/relay" dash

echo; echo "passed $pass, failed $fail"; [ "$fail" = 0 ]
