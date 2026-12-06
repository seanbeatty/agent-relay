#!/usr/bin/env bash
# relay split characterization: one scenario through bin/relay and bin/relay-inbox (directory store,
# fake registry, fake courier, fake inbox socket); the normalised transcript (every CLI output, every
# store and state file: relay message JSON, receipts, keys) must equal tests/fixtures/relay-split/golden.txt.
# Regenerate on purpose only: UPDATE_GOLDEN=1 tests/test-relay-split.sh   (then read the diff).
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
FIX="$ROOT/tests/fixtures/relay-split"
pass=0; fail=0
ok() { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
no() { printf '   FAIL  %s\n' "$1"; fail=$((fail+1)); }
tmp="$(mktemp -d /tmp/rsplit-t.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
export XDG_CONFIG_HOME="$tmp/xdg"; unset RELAY_CONFIG

"$PY" "$FIX/drive.py" "$ROOT" > "$tmp/got.txt" 2>&1 </dev/null
if [ "${UPDATE_GOLDEN:-}" = 1 ]; then cp "$tmp/got.txt" "$FIX/golden.txt"; echo "golden rewritten"; fi
if diff -u "$FIX/golden.txt" "$tmp/got.txt" > "$tmp/diff.txt"; then ok "scenario transcript equals golden"
else no "scenario transcript differs from golden"; head -60 "$tmp/diff.txt"; fi

# edge cases (each pinned on its own so a behaviour fix touches one assertion)
export RELAY_STORE="dir:$tmp/store" RELAY_SESSIONS_DIR="$tmp/sess" RELAY_STATE_DIR="$tmp/state" RELAY_ASSUME_ALIVE=1 RELAY_HOST=h1
mkdir -p "$tmp/store/relay/receipts" "$tmp/sess" "$tmp/state"
printf '{"id":"20261104T100000-abcdef","to":"s-a","host":"h1","detail":"d","at":"t"}' > "$tmp/store/relay/receipts/20261104T100000-abcdef.json"
out="$("$PY" "$ROOT/bin/relay" status </dev/null 2>&1)"; rc=$?
STATUS_NOSTATUS_RC=$rc; STATUS_NOSTATUS_OUT="$out"
printf '[1,2]' > "$tmp/sess/7.json"
out="$("$PY" "$ROOT/bin/relay" sessions </dev/null 2>&1)"; rc=$?
LIST_RC=$rc; LIST_OUT="$out"
# expectations are set per commit; see below
EXPECT_STATUS_NOSTATUS_RC=0; EXPECT_STATUS_NOSTATUS_OUT="unknown"
EXPECT_LIST_RC=0; EXPECT_LIST_OUT="no live named sessions"
if [ "$STATUS_NOSTATUS_RC" = "$EXPECT_STATUS_NOSTATUS_RC" ] && printf '%s' "$STATUS_NOSTATUS_OUT" | grep -qF "$EXPECT_STATUS_NOSTATUS_OUT"; then ok "status on a receipt with no status field: rc=$STATUS_NOSTATUS_RC"; else no "status no-status: rc=$STATUS_NOSTATUS_RC $STATUS_NOSTATUS_OUT"; fi
if [ "$LIST_RC" = "$EXPECT_LIST_RC" ] && printf '%s' "$LIST_OUT" | grep -qF "$EXPECT_LIST_OUT"; then ok "sessions with a non-dict registry file: rc=$LIST_RC"; else no "sessions non-dict: rc=$LIST_RC $LIST_OUT"; fi

n="$(RELAY_SESSIONS_DIR="$tmp/sess" "$PY" -I -c 'import sys; sys.path.insert(0, sys.argv[1]); from relaylib import session_inbox as si; print(len(si.registry(sys.argv[2], assume_alive=True)))' "$ROOT/bin" "$tmp/sess" 2>&1)"
if [ "$n" = "0" ]; then ok "session_inbox.registry skips a non-dict registry file"; else no "registry non-dict: $n"; fi

echo "relay-split: $pass passed, $fail failed"
[ "$fail" = 0 ]
