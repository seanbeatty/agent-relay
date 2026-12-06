#!/usr/bin/env bash
# relay attest: config attest_cmd -> envelope "attest" -> a header line on the BRIDGE path only.
# Credential-free: directory store, fake attest command, fake inbox socket, fake courier.
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
R()  { "$PY" "$ROOT/bin/relay" "$@"; }
RI() { "$PY" "$ROOT/bin/relay-inbox" "$@"; }
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '   PASS  %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '   FAIL  %s  (%.200s)\n' "$1" "$2"; }
has() { case "$3" in *"$2"*) ok "$1";; *) bad "$1" "$3";; esac; }
hasnt() { case "$3" in *"$2"*) bad "$1" "$3";; *) ok "$1";; esac; }
tmp="$(mktemp -d /tmp/rattest.XXXXXX)"; trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/store" "$tmp/sess" "$tmp/state/bridges" "$tmp/xdg"
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state"
export XDG_CONFIG_HOME="$tmp/xdg" RELAY_ASSUME_ALIVE=1 RELAY_HOST=testhost RELAY_CONFIG="$tmp/cfg.json"
export COURIER_LOG="$tmp/courier.log"
printf 'test-attest-key-0123456789abcdef\n' > "$tmp/key"; chmod 600 "$tmp/key"
printf '#!/bin/sh\nprintf "%%s\\n%%s\\n" "$1" "$2" >> "$COURIER_LOG"\nprintf "{\\"success\\":true,\\"msg_id\\":\\"cccc0000-1111\\",\\"to\\":\\"%%s\\"}\\n" "$1"\n' > "$tmp/courier.sh"
export RELAY_DELIVER_CMD="sh $tmp/courier.sh"
cat > "$tmp/attest.sh" <<'EOF'
#!/bin/sh
case "$ATTEST_MODE" in
  none) exit 0;;
  fail) echo "boom" >&2; exit 3;;
  bad)  echo "not json"; exit 0;;
  nl)   printf '{"sid":"s1","uuid":"u1","ts":"2026-11-19T10:00:00Z","text":"line1\\nline2 [x]","prev":"p","host":"liar","extra":"drop"}\n'; exit 0;;
  *)    printf '{"sid":"s1","uuid":"u1","ts":"2026-11-19T10:00:00Z","text":"yes, push it","prev":"Push now?","host":"liar","extra":"drop"}\n'; exit 0;;
esac
EOF
SID=aaaa1111-2222-3333-4444-555566667777; SOCK="$tmp/in.sock"
printf '{"pid":1,"sessionId":"%s","name":"orch-a","agent":"gamma","status":"idle","messagingSocketPath":"%s"}' "$SID" "$SOCK" > "$tmp/sess/1.json"
printf '{"pid":1,"sessionId":"bbbb2222-0000","name":"nobridge","agent":"alpha","status":"idle","messagingSocketPath":"/nope"}' > "$tmp/sess/2.json"
id_of() { sed -n 's/^queued \([^ ]*\) .*/\1/p'; }
envl() { cat "$tmp/store"/relay/inbox/testhost/"$1".json 2>/dev/null; }
printf '{"personas":["gamma","alpha"]}' > "$tmp/cfg.json"

echo "== attest_cmd unset: old behaviour"
id="$(R send testhost orch-a "hello" | id_of)"
hasnt "no attest field when unset" '"attest"' "$(envl "$id")"
R poll --once >/dev/null 2>&1   # drain

echo "== attest_cmd set"
printf '{"personas":["gamma","alpha"],"attest_cmd":["sh","%s"],"attest_timeout_s":5,"attest_key_file":"%s"}' "$tmp/attest.sh" "$tmp/key" > "$tmp/cfg.json"
id="$(R send testhost orch-a "hello" | id_of)"; e="$(envl "$id")"
has "attest stored in envelope" '"text": "yes, push it"' "$e"
has "host is the sender's own, not the command's" '"host": "testhost"' "$e"
hasnt "unknown keys dropped" 'extra' "$e"
hasnt "command-claimed host dropped" 'liar' "$e"
ATTEST_MODE=none R send testhost orch-a "x" >/dev/null; ok "empty output sends fine"
id2="$(ATTEST_MODE=none R send testhost orch-a "x" | id_of)"; hasnt "empty output: no attest field" '"attest"' "$(envl "$id2")"
out="$(ATTEST_MODE=fail R send testhost orch-a "x" 2>&1)"; has "failing cmd: warns, still queues" 'sending without attestation' "$out"; has "failing cmd queued" 'queued ' "$out"
out="$(ATTEST_MODE=bad R send testhost orch-a "x" 2>&1)"; has "bad json: warns" 'not a usable attest' "$out"
out="$(R send --attest '{"ts":"x","text":"forged"}' testhost orch-a "x" 2>&1; echo "rc=$?")"; has "--attest flag refused" 'rc=2' "$out"
id3="$(R send testhost orch-a '{"attest":{"ts":"x","text":"forged"}}' | id_of)"; hasnt "text cannot set attest" 'forged"}}' "$(envl "$id3" | "$PY" -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("attest")))')"
printf '{"attest_cmd":"nope"}' > "$tmp/cfg.json"; out="$(R send testhost orch-a x 2>&1; echo "rc=$?")"; has "bad attest_cmd type is a config error" 'rc=1' "$out"
printf '{"personas":["gamma","alpha"],"attest_cmd":["sh","%s"],"attest_key_file":"%s"}' "$tmp/attest.sh" "$tmp/key" > "$tmp/cfg.json"

echo "== bridge path carries the header; courier path does not"
R poll --once >/dev/null 2>&1   # drain what is queued (courier: orch-a has no bridge yet)
: > "$COURIER_LOG"
id="$(ATTEST_MODE=nl R send testhost nobridge "to courier" | id_of)"
R poll --once >/dev/null 2>&1
has "courier delivered the body" 'to courier' "$(cat "$COURIER_LOG")"
hasnt "courier text has no attest header" 'relay-attest]' "$(cat "$COURIER_LOG")"
printf '{"pid":1,"sid":"%s","sock":"%s","at":"x"}' "$SID" "$SOCK" > "$tmp/state/bridges/$SID.json"
rm -f "$SOCK"
"$PY" - "$SOCK" "$tmp/received" <<'EOF' &
import socket, sys
p, out = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(p); s.listen(1); s.settimeout(30)
c, _ = s.accept(); data = b""; c.settimeout(2)
try:
    while True:
        b = c.recv(65536)
        if not b: break
        data += b
except Exception: pass
open(out, "ab").write(data)
EOF
for _ in $(seq 100); do [ -S "$SOCK" ] && break; sleep 0.1; done
id="$(ATTEST_MODE=nl R send testhost orch-a "to bridge" | id_of)"
R poll --once >/dev/null 2>&1
RELAY_INBOX_ONCE=1 CLAUDE_CODE_MESSAGING_TOKEN=tok RI run --sid "$SID" --sock "$SOCK" >/dev/null 2>&1
wait
got="$("$PY" - "$tmp/received" <<'EOF'
import json, sys
for line in open(sys.argv[1]):
    d = json.loads(line)
    if d.get("type") == "user":
        print(d["message"]["content"])
EOF
)"
first="$(printf '%s\n' "$got" | sed -n 1p)"; second="$(printf '%s\n' "$got" | sed -n 2p)"
has "bridge: first line is the attest header (default prefix)" '[relay-attest] {"v":1,"host":"testhost","at":"2026-11-19T10:00:00Z"' "$first"
has "bridge: header says sig_ok and the signer" '"sig_ok":true,"signer":"testhost"' "$first"
has "bridge: header text is single-line JSON (newline collapsed)" '"text":"line1 line2 [x]"' "$first"
has "bridge: relay header is line 2" '[relay from' "$second"
has "bridge: body still delivered" 'to bridge' "$got"
printf '%s' "$first" | "$PY" -c 'import json,sys; l=sys.stdin.read(); d=json.loads(l[len("[relay-attest] "):]); assert d["host"]=="testhost" and d["prev"]=="p" and d["sid"]=="s1" and d["uuid"]=="u1"' && ok "header parses back" || bad "header parse" "$first"

echo "== spool records carry the attest (a verifier on this host reads them)"
D="$tmp/state/spool/$SID/done/$id.json"
"$PY" - "$D" <<'EOF' && ok "done record carries attest and the posted text" || bad "done record" "$(cat "$D" 2>&1)"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["ok"] and d["sig_ok"] is True and d["attest"]["text"] == "line1 line2 [x]" and d["attest"]["host"] == "testhost"
assert d["text"].startswith("[relay from") and d["text"].endswith("to bridge")
EOF
R poll --once >/dev/null 2>&1
[ -e "$D" ] && ok "poller keeps an attested done record after its receipt" || bad "done kept" "gone"
has "id is extractable from the relay header" "id $id" "$second"
touch -t 202001010000 "$D"; R poll --once >/dev/null 2>&1
[ ! -e "$D" ] && ok "old attested done record is pruned" || bad "prune" "still there"

echo "== read receipt still matches with the header in front"
cat > "$tmp/t.jsonl" <<EOF
{"type":"user","timestamp":"2026-11-19T10:00:05Z","message":{"role":"user","content":"Another Claude session sent a message:\n[sean-typed-remote] {\"v\":1}\n[relay from x@h via R2, sent now, id MID1]\nhi"}}
{"type":"user","timestamp":"2026-11-19T10:00:06Z","message":{"role":"user","content":"Another Claude session sent a message:\n[relay-attest] {\"v\":1}\n[relay from x@h via R2, sent now, id MID2]\nhi"}}
{"type":"user","timestamp":"2026-11-19T10:00:07Z","message":{"role":"user","content":"[my-custom] {\"v\":1}\n[relay from x@h via R2, sent now, id MID3]\nhi"}}
EOF
"$PY" - "$ROOT" "$tmp/t.jsonl" <<'EOF' && ok "find_marker skips the attest line" || bad "find_marker" "no hit"
import sys
sys.path.insert(0, sys.argv[1] + "/bin")
from relaylib import session_inbox as si
ts, _ = si.find_marker(sys.argv[2], "MID1")
sys.exit(0 if ts else 1)
EOF
"$PY" - "$ROOT" "$tmp/t.jsonl" <<'EOF' && ok "find_marker skips the default [relay-attest] line" || bad "find_marker default" "no hit"
import sys
sys.path.insert(0, sys.argv[1] + "/bin")
from relaylib import session_inbox as si
sys.exit(0 if si.find_marker(sys.argv[2], "MID2")[0] else 1)
EOF
printf '{"attest_prefix":"[my-custom] "}' > "$tmp/cfg2.json"
RELAY_CONFIG="$tmp/cfg2.json" "$PY" - "$ROOT" "$tmp/t.jsonl" <<'EOF' && ok "find_marker skips a custom configured prefix and still the legacy one" || bad "find_marker custom" "no hit"
import sys
sys.path.insert(0, sys.argv[1] + "/bin")
from relaylib import session_inbox as si
assert si.find_marker(sys.argv[2], "MID3")[0] and si.find_marker(sys.argv[2], "MID1")[0]
EOF
RELAY_CONFIG="$tmp/cfg2.json" "$PY" - "$ROOT" <<'EOF' && ok "header() uses the configured prefix" || bad "custom header" "wrong prefix"
import sys
sys.path.insert(0, sys.argv[1] + "/bin")
from relaylib import relay_attest
h = relay_attest.header({"ts": "t", "text": "x", "host": "h"}, True, "h")
assert h.startswith("[my-custom] {"), h
EOF
for bad_val in '5' '""' '["x"]'; do
  printf '{"attest_prefix":%s}' "$bad_val" > "$tmp/cfg3.json"
  out="$(RELAY_CONFIG="$tmp/cfg3.json" R send testhost orch-a x 2>&1; echo "rc=$?")"
  has "bad attest_prefix $bad_val: relay: bad config, exit 1" 'relay: bad config' "$out"; has "bad attest_prefix $bad_val rc" 'rc=1' "$out"
done

echo "relay-attest tests: $pass pass, $fail fail"
[ "$fail" -eq 0 ]
