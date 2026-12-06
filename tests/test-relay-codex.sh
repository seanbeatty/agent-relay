#!/usr/bin/env bash
# relay <-> Codex: codex as a real target (mailbox, receipts, no no-target notices) and as a real sender
# (spool fallback for a no-network sandbox). Credential-free: directory store, fake courier, fake registry.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R() { "$PY" "$ROOT/bin/relay" "$@" </dev/null; }
pass=0; fail=0
ok() { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
no() { printf '   FAIL  %s\n' "$1"; fail=$((fail+1)); }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else no "$1 (wanted [$2] in: $(printf '%s' "$3" | head -c 300))"; fi; }
lacks() { if printf '%s' "$3" | grep -qF -- "$2"; then no "$1 (found [$2])"; else ok "$1"; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg"; export RELAY_CONFIG="$tmp/relay-config.json"
printf '{"personas":["alpha","beta","gamma"],"host_aliases":{"east":"host-east","west":"host-west"}}' > "$tmp/relay-config.json"
export RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost RELAY_CODEX_DIR="$tmp/codex" RELAY_NOTIFY_AFTER=0
cat > "$tmp/courier.sh" <<'XEOF'
#!/usr/bin/env bash
printf '%s\n%s\n' "$1" "$2" >> "$COURIER_LOG"
printf '{"success":true,"msg_id":"aaaabbbb-0000","to":"%s"}\n' "$1"
XEOF
export COURIER_LOG="$tmp/courier.log" RELAY_DELIVER_CMD="bash $tmp/courier.sh"
printf '{"pid":1,"sessionId":"0123abcd-1111","name":"agent-x","agent":"alpha","status":"idle"}' > "$tmp/sess/1.json"
id_of() { sed -n -E 's/^(queued|spooled) ([^ ]*) .*/\2/p' | head -1; }
codex() { RELAY_AS_CODEX=1 "$@"; }
sbox() { RELAY_AS_CODEX=1 RELAY_SPOOL_ONLY=1 "$@"; }

echo "== claude -> codex"
out="$(CLAUDE_CODE_SESSION_ID=abcdef123456-0000 R send testhost codex "check the sweep" 2>&1)"; ID1="$(printf '%s\n' "$out" | id_of)"
has "send to codex is accepted and queued" "queued $ID1 -> codex@testhost" "$out"
R poll --once >/dev/null 2>&1
st="$(R status "$ID1" 2>&1)"
has "receipt is queued-for-codex" '"status": "queued-for-codex"' "$st"
has "verdict says waiting for codex" "WAITING FOR CODEX" "$st"
[ ! -e "$tmp/store/relay/inbox/testhost/$ID1.json" ] && ok "R2 inbox copy moved out" || no "R2 inbox copy still there"
[ -f "$tmp/codex/inbox/$ID1.json" ] && ok "message is in the codex mailbox" || no "mailbox file missing"
R poll --once >/dev/null 2>&1; R poll --once >/dev/null 2>&1
all="$(R status 2>&1)"
lacks "no no-target in any receipt" "no-target" "$all"
lacks "no delivery-failure notice queued for the sender" "delivery failure" "$(cat "$tmp"/store/relay/inbox/*/*.json 2>/dev/null; cat "$tmp"/codex/inbox/*.json 2>/dev/null)"
[ ! -s "$tmp/courier.log" ] && ok "no courier call for a codex target" || no "courier was called"

echo "== codex reads its mail"
out="$(R inbox 2>&1)"
has "inbox lists it UNREAD" "UNREAD $ID1" "$out"
has "inbox --brief prints the count line" "relay mail for Codex: 1 unread of 1" "$(R inbox --brief 2>&1)"
out="$(codex R inbox read "$ID1" 2>&1)"
has "read prints the relay header" "[relay from shell@testhost" "$out"
has "read prints the text" "check the sweep" "$out"
has "read uploads the receipt when the network is up" "receipt uploaded" "$out"
st="$(R status "$ID1" 2>&1)"
has "sender's status shows read" "verdict: READ" "$st"
has "inbox now lists it as read" "read   $ID1" "$(R inbox 2>&1)"
out="$(R inbox ack "$ID1" 2>&1)"
has "ack closes it" "acked" "$out"
has "inbox is empty after ack" "no pending Codex mail" "$(R inbox 2>&1)"
[ -z "$(R inbox --brief 2>&1)" ] && ok "--brief is silent when empty" || no "--brief not silent"
out="$(R inbox read nosuchid 2>&1)"; rc=$?
[ $rc = 1 ] && has "read of an unknown id errors" "no message nosuchid" "$out" || no "unknown id rc=$rc"

echo "== labels"
R send testhost codex:foo "for foo" >/dev/null 2>&1; R send testhost codex:bar "for bar" >/dev/null 2>&1; R poll --once >/dev/null 2>&1
has "--target codex:foo shows foo" "to codex:foo" "$(R inbox --target codex:foo 2>&1)"
lacks "--target codex:foo hides bar" "codex:bar" "$(R inbox --target codex:foo 2>&1)"
has "plain inbox shows both" "to codex:bar" "$(R inbox 2>&1)"
out="$(R inbox --target beta 2>&1)"; rc=$?
[ $rc = 2 ] && ok "non-codex --target refused" || no "non-codex target rc=$rc"

echo "== spool fallback: read receipt from a no-network sandbox"
R send testhost codex "second" >/dev/null 2>&1; R poll --once >/dev/null 2>&1
ID2="$(R inbox --json | "$PY" -c 'import json,sys; print([m["id"] for m in json.load(sys.stdin) if m["text"]=="second"][0])')"
out="$(sbox R inbox read "$ID2" 2>&1)"
has "read in a sandbox spools the receipt" "receipt spooled" "$out"
has "receipt not in R2 yet" "queued-for-codex" "$(R status "$ID2" 2>&1 | grep '"status"')"
R poll --once >/dev/null 2>&1
has "poller uploads the spooled receipt" "verdict: READ" "$(R status "$ID2" 2>&1)"
[ -z "$(ls "$tmp/codex/outbox" 2>/dev/null)" ] && ok "outbox emptied" || no "outbox not empty"

echo "== codex -> claude, from a no-network sandbox"
out="$(sbox R send testhost agent-x "codex says hi" 2>&1)"; ID3="$(printf '%s\n' "$out" | id_of)"
has "send spools instead of failing" "spooled $ID3 -> agent-x@testhost" "$out"
[ ! -e "$tmp/store/relay/inbox/testhost/$ID3.json" ] && ok "nothing in R2 before the poller runs" || no "uploaded early"
has "status in the sandbox says SPOOLED" "SPOOLED" "$(sbox R status "$ID3" 2>&1)"
R poll --once >/dev/null 2>&1
has "poller delivered it to the Claude session" "codex says hi" "$(cat "$tmp/courier.log")"
has "header names codex@host" "[relay from codex@testhost" "$(cat "$tmp/courier.log")"
has "reply address is codex" "reply-to testhost/codex" "$(cat "$tmp/courier.log")"
st="$(R status "$ID3" 2>&1)"
has "receipt records the codex sender" '"from": "codex@testhost"' "$st"
has "receipt carries from_sid codex" '"from_sid": "codex"' "$st"

echo "== claude replies to codex"
out="$(R reply "$ID3" "thanks codex" 2>&1)"; ID4="$(printf '%s\n' "$out" | id_of)"
has "reply goes to the codex target" "queued $ID4 -> codex@testhost" "$out"
R poll --once >/dev/null 2>&1
has "reply lands in the mailbox" "thanks codex" "$(R inbox read "$ID4" 2>&1)"

echo "== codex replies from the sandbox using the mailbox copy"
out="$(CLAUDE_CODE_SESSION_ID=abcdef123456-0000 R send testhost codex "question?" 2>&1)"; ID5="$(printf '%s\n' "$out" | id_of)"
R poll --once >/dev/null 2>&1
out="$(sbox R reply "$ID5" "answer" 2>&1)"
has "sandbox reply spools to the sender's session" "spooled" "$out"
has "reply addressed to the sender's exact session id" "abcdef123456-0000" "$(cat "$tmp"/codex/outbox/*.json)"

echo "== sender identity and label"
out="$(RELAY_CODEX_LABEL=lab1 sbox R send testhost agent-x "labelled" 2>&1)"; ID6="$(printf '%s\n' "$out" | id_of)"
R poll --once >/dev/null 2>&1
has "from_sid carries the label" '"from_sid": "codex:lab1"' "$(R status "$ID6" 2>&1)"

echo "== a Claude session is never mistaken for codex"
out="$(CLAUDE_CODE_SESSION_ID=abcdef123456-0000 RELAY_AS_CODEX=1 R send testhost agent-x "from claude" 2>&1)"; ID7="$(printf '%s\n' "$out" | id_of)"
R poll --once >/dev/null 2>&1
has "claude session keeps its own identity" '"from_sid": "abcdef123456-0000"' "$(R status "$ID7" 2>&1)"

echo "== inbox --brief (what a session-start hook prints)"
R send testhost codex "for the hook" >/dev/null 2>&1; R poll --once >/dev/null 2>&1
out="$(RELAY_SPOOL_ONLY=1 R inbox --brief 2>&1)"
has "brief prints the pending line" "relay mail for Codex:" "$out"

echo "relay-codex: $pass passed, $fail failed"
[ "$fail" = 0 ]
