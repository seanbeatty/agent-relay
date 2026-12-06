#!/usr/bin/env bash
# relay config: credential-free. Covers the generic hook points: personas, host_aliases, ticks,
# status_files, escalation wording, a bad config, and plain behaviour with no config at all.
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
    printf '   PASS  %-48s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-48s exit %s (want %s), out: %.160s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
nott() { # name, forbidden_substring, command...   (exit code ignored)
  local name="$1" bad="$2"; shift 2
  local out; out="$("$@" 2>&1)"
  if printf '%s' "$out" | grep -qF -- "$bad"; then
    printf '   FAIL  %-48s found [%s] in: %.120s\n' "$name" "$bad" "$out"; fail=$((fail+1))
  else
    printf '   PASS  %-48s\n' "$name"; pass=$((pass+1))
  fi
}
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state" "$tmp/xdg"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost
unset RELAY_CONFIG RELAY_ESCALATE_CONFIG
printf '#!/bin/sh\nprintf "{\\"success\\":true,\\"msg_id\\":\\"aaaabbbb-0000\\",\\"to\\":\\"%%s\\"}\\n" "$1"\n' > "$tmp/courier.sh"; chmod +x "$tmp/courier.sh"
export RELAY_DELIVER_CMD="sh $tmp/courier.sh"
sess() { printf '{"pid":1,"sessionId":"%s","name":"%s","agent":"%s","status":"idle"}' "$2" "$3" "$4" > "$tmp/sess/$1.json"; }
sess 1 0123abcd-1111 main-a alpha

echo "== no config: plain defaults"
t "status works with no config"            0 "" R status
t "an agent name is not special"           0 "no-target" sh -c "id=\$('$PY' '$ROOT/bin/relay' send testhost alpha hi 2>&1 | sed -n 's/^queued \\([^ ]*\\) .*/\\1/p'); '$PY' '$ROOT/bin/relay' poll --once >/dev/null 2>&1; '$PY' '$ROOT/bin/relay' status \$id"
nott "no config: no vault or tick wording" "vault" R dash
t "poll --once works, no ticks"            0 "" R poll --once

echo "== config: personas and aliases"
cfg="$tmp/c.json"; export RELAY_CONFIG="$cfg"
printf '{"personas":["alpha"],"host_aliases":{"east":"host-east"}}' > "$cfg"
id=$(R send testhost alpha hi 2>&1 | sed -n 's/^queued \([^ ]*\) .*/\1/p'); R poll --once >/dev/null 2>&1
t "persona name resolves to its one session" 0 "delivered" R status "$id"
t "alias is canonicalised on send"          4 "-> main-a@host-east" R send east main-a hi
t "an alias inbox is drained"               0 "" R poll --once

echo "== config: errors are loud"
printf '{not json' > "$cfg"
t "unparseable config exits 1"             1 "bad config" R send testhost main-a x
printf '[1,2]' > "$cfg"
t "non-object config exits 1"              1 "bad config" R send testhost main-a x
printf '{"host_aliases":["alpha"]}' > "$cfg"
t "wrong type for a key exits 1"           1 "must be a dict" R send testhost main-a x
export RELAY_CONFIG="$tmp/missing.json"
t "RELAY_CONFIG that does not exist"       1 "does not exist" R send testhost main-a x
export RELAY_CONFIG="$cfg"

echo "== config: escalation wording"
printf '{"escalation":{"who":"the duty officer"}}' > "$cfg"
t "urgent names who is paged"              0 "the duty officer is paged" R send --urgent testhost main-a "now"

echo "== config: status_files ride the heartbeat and show in dash"
printf '{"state":"degraded","n":3,"secret":"nope"}' > "$tmp/ext.json"
printf '{"status_files":[{"name":"ext","path":"%s","fields":["state","n"]}]}' "$tmp/ext.json" > "$cfg"
R poll --once >/dev/null 2>&1
t "heartbeat carries the named fields"     0 '"state": "degraded"' cat "$tmp/store/relay/heartbeat/testhost.json"
nott "heartbeat leaves other fields out"   "nope" cat "$tmp/store/relay/heartbeat/testhost.json"
t "dash --json has <name>_words"           0 "ext_words" R dash --json
printf '{"status_files":[{"name":"ext","path":"%s/absent.json","fields":["state"]}]}' "$tmp" > "$cfg"
t "an absent status file is simply absent" 0 "" R poll --once

echo "== config: ticks"
cat > "$tmp/ticktest.py" <<'EOF'
import json, os, sys, time
sys.path.insert(0, sys.argv[1] + "/bin")
tmp = sys.argv[2]
from relaylib import config, relay_poll
relay_poll.STATE_DIR = tmp + "/state"
cfg = json.load(open(os.environ["RELAY_CONFIG"]))
def run(spec, wait=1.5):
    t = relay_poll.Tick(spec)
    end = time.time() + wait
    while time.time() < end:
        t.step(); time.sleep(0.05)
    return t
marker = tmp + "/ran"
# 1. runs a child at its interval
run({"name": "a", "cmd": ["sh", "-c", "echo x >> " + marker], "every_s": 0.3})
n = len(open(marker).read().split())
print("runs-repeatedly", n >= 3)
# 2. every_s 0 = never
os.path.exists(tmp + "/never") and os.remove(tmp + "/never")
run({"name": "b", "cmd": ["sh", "-c", "touch " + tmp + "/never"], "every_s": 0}, 0.5)
print("zero-never", not os.path.exists(tmp + "/never"))
# 3. a child past timeout_s is killed
t = run({"name": "c", "cmd": ["sh", "-c", "sleep 30"], "every_s": 100, "timeout_s": 0.4}, 1.2)
print("timeout-kills", t.proc is None)
# 4. timeout_s 0 never kills
t = run({"name": "d", "cmd": ["sh", "-c", "sleep 30"], "every_s": 100, "timeout_s": 0}, 1.0)
alive = t.proc is not None and t.proc.poll() is None
if alive: t.proc.kill()
print("zero-timeout-never-kills", alive)
# 5. enabled_if gates on a json file
gate = tmp + "/gate.json"
open(gate, "w").write('{"enabled": false}')
os.path.exists(tmp + "/gated") and os.remove(tmp + "/gated")
spec = {"name": "e", "cmd": ["sh", "-c", "touch " + tmp + "/gated"], "every_s": 0.2,
        "enabled_if": {"json_file": gate, "key": "enabled", "equals": True}}
run(spec, 0.8); off = not os.path.exists(tmp + "/gated")
open(gate, "w").write('{"enabled": true}')
run(spec, 0.8); on = os.path.exists(tmp + "/gated")
print("enabled_if", off and on)
# 6. a configured path that is not installed is skipped quietly
t = run({"name": "f", "cmd": [tmp + "/no/such/script"], "every_s": 0.2}, 0.6)
print("missing-script-skipped", t.proc is None)
# 7. log:true appends output under the state dir; {python} expands
run({"name": "g", "cmd": ["{python}", "-c", "print('hello-tick')"], "every_s": 100, "log": True}, 1.0)
print("log-and-python", "hello-tick" in open(tmp + "/state/g-tick.log").read())
# 8. env override of the interval
os.environ["RELAY_TICK_EVERY_H"] = "0"
os.path.exists(tmp + "/h") and os.remove(tmp + "/h")
run({"name": "h", "cmd": ["sh", "-c", "touch " + tmp + "/h"], "every_s": 0.1}, 0.5)
print("env-override", not os.path.exists(tmp + "/h"))
# 8b. $VAR in path-like args and enabled_if is expanded; a $ inside a script arg is left alone
os.environ["RT_DIR"] = tmp
run({"name": "j", "cmd": ["sh", "-c", "touch $RT_DIR/j-script"], "every_s": 100}, 0.6)
run({"name": "k", "cmd": ["sh", "-c", "touch \"$1\"", "sh", "$RT_DIR/k-arg"], "every_s": 100}, 0.6)
print("expandvars", os.path.exists(tmp + "/j-script") and os.path.exists(tmp + "/k-arg"))
# 9. a malformed spec never raises out of step()
t = relay_poll.Tick({"name": "i", "cmd": ["{python}"], "every_s": 0.1, "enabled_if": {"nokeys": 1}})
t.step(); time.sleep(0.2); t.step()
print("bad-spec-contained", True)
EOF
printf '{}' > "$cfg"
tick_out="$("$PY" "$tmp/ticktest.py" "$ROOT" "$tmp" 2>&1)"
for k in runs-repeatedly zero-never timeout-kills zero-timeout-never-kills expandvars enabled_if missing-script-skipped log-and-python env-override bad-spec-contained; do
  t "tick: $k" 0 "$k True" printf '%s' "$tick_out"
done

echo "== config: a configured tick really runs under poll"
printf '{"ticks":[{"name":"mark","cmd":["sh","-c","touch %s/polled"],"every_s":1}]}' "$tmp" > "$cfg"
"$PY" "$ROOT/bin/relay" poll --interval 1 >"$tmp/poll.out" 2>&1 &
echo $! > "$tmp/pid"
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$tmp/polled" ] && break; sleep 1; done
kill "$(cat "$tmp/pid")" 2>/dev/null
t "poll runs the configured tick"          0 "" test -f "$tmp/polled"
rm -f "$tmp/polled"
R poll --once >/dev/null 2>&1
t "poll --once never runs ticks"           1 "" test -f "$tmp/polled"

echo "relay-config: $pass passed, $fail failed"
[ "$fail" = 0 ]
