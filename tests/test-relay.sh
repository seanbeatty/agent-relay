#!/usr/bin/env bash
# relay: credential-free. Directory store + fake courier + fake session registry.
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
  if [ "$rc" = "$want" ] && printf '%s' "$out" | grep -qF -- "$needle"; then
    printf '   PASS  %-44s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-44s exit %s (want %s), out: %.120s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg"; export RELAY_CONFIG="$tmp/relay-config.json"
printf '{"personas":["alpha","beta","gamma"],"host_aliases":{"east":"host-east","west":"host-west"}}' > "$tmp/relay-config.json"
export RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost

# fake courier: records what it was asked to deliver, prints a success result
cat > "$tmp/courier.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"aaaabbbb-0000","to":"%s"}\n' "$1"
EOF
cat > "$tmp/badcourier.sh" <<'EOF'
#!/usr/bin/env bash
echo "SendMessage is not available"
EOF
chmod +x "$tmp/courier.sh" "$tmp/badcourier.sh"
export COURIER_LOG="$tmp/courier.log" RELAY_DELIVER_CMD="bash $tmp/courier.sh"

sess() { printf '{"pid":1,"sessionId":"%s","name":"%s","agent":"%s","status":"idle"}' "$2" "$3" "$4" > "$tmp/sess/$1.json"; }
sess 1 0123abcd-1111 burn-controller alpha
sess 2 4567efef-2222 beta-main beta
sess 3 89ab0000-3333 gamma-a gamma
sess 4 89ab1111-4444 gamma-b gamma

id_of() { sed -n 's/^queued \([^ ]*\) .*/\1/p'; }
status_of() { R status "$1" | sed -n 's/.*"status": "\([^"]*\)".*/\1/p'; }

echo "== relay: usage"
t "no args -> usage, exit 2"            2 "relay send"       R
t "unknown command"                     1 "unknown command"  R frob
t "send needs 3 args"                   2 "usage: relay send" R send testhost

echo "== relay: send warns when the target host has no poller"
t "send with no heartbeat warns"        4 "no poller heartbeat" R send testhost burn-controller hi

echo "== relay: delivery by name, persona, id prefix"
: > "$COURIER_LOG"
R poll --once >/dev/null
t "poll delivered to name"              0 "burn-controller"  cat "$COURIER_LOG"
t "relay prefix carries origin + id"    0 "[relay from shell@testhost via R2" cat "$COURIER_LOG"
t "inbox emptied after delivery"        0 "no queued messages" R ls testhost
t "heartbeat written by poll"           0 "heartbeat testhost: 0 min ago" R ls

id=$(R send testhost beta "persona msg" | id_of); R poll --once >/dev/null
t "persona with one live session"       0 "delivered"        status_of "$id"
id=$(R send testhost 4567efef "id msg" | id_of); R poll --once >/dev/null
t "sessionId prefix resolves"           0 "delivered"        status_of "$id"
t "send after heartbeat: no warning"    1 "0"                bash -c "'$PY' '$ROOT/bin/relay' send testhost beta-main x 2>&1 | grep -c WARNING"
R poll --once >/dev/null

echo "== relay: never guesses"
id=$(R send testhost gamma "which one" | id_of); R poll --once >/dev/null
t "two live gammas -> ambiguous"       0 "ambiguous"        status_of "$id"
t "ambiguous message stays queued"      0 "$id"              R ls testhost
t "ambiguous names candidates"          0 "gamma-a, gamma-b" R status "$id"
R poll --once >/dev/null
t "no duplicate receipt per poll"       0 "1"                bash -c "grep -c '$id ambiguous' '$tmp/state/relay.log'"
RELAY_TTL=0 R poll --once >/dev/null
t "past TTL -> expired"                 0 "expired"          status_of "$id"
t "expired message removed"             0 "no queued messages" R ls testhost

id=$(R send testhost nobody "x" | id_of); R poll --once >/dev/null
t "unknown target -> no-target + live list" 0 "burn-controller" R status "$id"
RELAY_TTL=0 R poll --once >/dev/null

echo "== relay: a dead session is not a target"
rm "$tmp/sess/2.json"
id=$(R send testhost beta "gone" | id_of); R poll --once >/dev/null
t "persona with no live session"        0 "no-target"        status_of "$id"
RELAY_TTL=0 R poll --once >/dev/null

echo "== relay: courier failure is loud, and not retried blindly"
id=$(R send testhost burn-controller "fail me" | id_of)
RELAY_DELIVER_CMD="bash $tmp/badcourier.sh" R poll --once >/dev/null
t "courier without success -> failed"   0 "failed"           status_of "$id"
t "failed message not left to re-send"  0 "no queued messages" R ls testhost

echo "== relay: unreachable is not empty"
t "missing store dir -> exit 3"         3 "cannot reach store" env RELAY_STORE="dir:$tmp/nope" "$PY" "$ROOT/bin/relay" ls
t "poll on missing store -> exit 3"     3 "cannot reach store" env RELAY_STORE="dir:$tmp/nope" "$PY" "$ROOT/bin/relay" poll --once
t "status unknown id"                   1 "unknown id"       R status 2026-nope

echo "== relay: host aliases and short ids"
out="$(RELAY_HOST=host-east R send east burn-controller "via alias")"; id="$(printf '%s' "$out" | id_of)"
t "send to alias lands in canonical inbox"  0 "relay/inbox/host-east/$id.json" R ls east
mkdir -p "$tmp/store/relay/inbox/east"
printf '{"id":"20260101T000000-dd0001","to":"burn-controller","host":"east","text":"old alias","sent_epoch":%s}' "$(date +%s)" > "$tmp/store/relay/inbox/east/20260101T000000-dd0001.json"
RELAY_HOST=host-east R poll --once >/dev/null
t "poller drains its alias inbox"       0 "delivered"        status_of 20260101T000000-dd0001
t "status takes the short id"           0 "delivered"        status_of dd0001

echo "== relay: message text is passed through untouched"
: > "$COURIER_LOG"
R send testhost burn-controller 'quotes "a" & $HOME `x`' >/dev/null; R poll --once >/dev/null
t "special characters survive"          0 'quotes "a" & $HOME `x`' cat "$COURIER_LOG"

echo
echo "relay: $pass passed, $fail failed"
[ "$fail" = 0 ]
