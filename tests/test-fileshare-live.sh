#!/usr/bin/env bash
# fileshare live round-trip tests against a REAL bucket. OPT-IN: set FILESHARE_LIVE=1
# (and have credentials at $FILESHARE_ENV or the default env file); otherwise it SKIPS.
# The point of these is the two paths where recv must REFUSE to
# delete, because a relay that deletes an unverified copy loses the file.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FS="$ROOT/bin/fileshare"
ENVF="${FILESHARE_ENV:-${XDG_CONFIG_HOME:-$HOME/.config}/fileshare/env}"
pass=0; fail=0
ok()   { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '   FAIL  %s -- %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

if [ "${FILESHARE_LIVE:-}" != 1 ]; then
  echo "== fileshare live: SKIPPED (opt in with FILESHARE_LIVE=1)"; exit 0
fi
if [ ! -f "$ENVF" ]; then
  echo "== fileshare live: SKIPPED (no credentials at $ENVF)"; exit 0
fi
if ! "$FS" check >/dev/null 2>&1; then
  echo "== fileshare live: SKIPPED (cannot reach R2)"; exit 0
fi

echo "== fileshare live: relay round trip and the two refusals"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
src="$tmp/payload.bin"; head -c 2048 /dev/urandom > "$src"
key="selftest-$$-$(date +%s).bin"

# 1. happy path: send, recv, bytes match, remote copy gone
"$FS" send "$src" "$key" >/dev/null 2>&1 || bad "send" "non-zero"
"$FS" recv "$key" "$tmp/out.bin" >/dev/null 2>&1 && ok "recv verified" || bad "recv verified"
cmp -s "$src" "$tmp/out.bin" && ok "bytes identical" || bad "bytes identical"
"$FS" ls 2>/dev/null | grep -q "^$key$" && bad "relay copy deleted" "still present" || ok "relay copy deleted"

# 2. checksum mismatch: must NOT delete, must NOT write dest
set -a; . "$ENVF"; set +a
EP="${FILESHARE_ENDPOINT:-${R2_ACCOUNT_ID:-}.r2.cloudflarestorage.com}"
case "$EP" in http*) ;; *) EP="https://$EP" ;; esac
B="$EP/${R2_BUCKET}"
badkey="selftest-bad-$$.bin"
printf 'corrupt\n' > "$tmp/bad.bin"
curl -sS -X PUT --aws-sigv4 "aws:amz:${FILESHARE_REGION:-auto}:s3" \
  --user "${R2_ACCESS_KEY_ID}:${R2_SECRET_ACCESS_KEY}" \
  --upload-file "$tmp/bad.bin" \
  -H "x-amz-meta-sha256: $(printf '0%.0s' $(seq 64))" \
  -o /dev/null "$B/$badkey"
"$FS" recv "$badkey" "$tmp/nope.bin" >/dev/null 2>&1
[ $? -ne 0 ] && ok "mismatch exits non-zero" || bad "mismatch exits non-zero"
[ -f "$tmp/nope.bin" ] && bad "mismatch does not write dest" "dest written" || ok "mismatch does not write dest"
"$FS" ls 2>/dev/null | grep -q "^$badkey$" && ok "mismatch keeps remote copy" || bad "mismatch keeps remote copy" "deleted!"
"$FS" rm "$badkey" >/dev/null 2>&1

# 3. no checksum metadata: downloads, but must NOT delete
plainkey="selftest-plain-$$.bin"
printf 'plain\n' > "$tmp/plain.bin"
"$FS" put "$tmp/plain.bin" "$plainkey" >/dev/null 2>&1
"$FS" recv "$plainkey" "$tmp/plain-out.bin" >/dev/null 2>&1
[ $? -eq 4 ] && ok "unverifiable exits 4" || bad "unverifiable exits 4"
"$FS" ls 2>/dev/null | grep -q "^$plainkey$" && ok "unverifiable keeps remote copy" || bad "unverifiable keeps remote copy" "deleted!"
"$FS" rm "$plainkey" >/dev/null 2>&1

# 4. reserved characters in the name: '+' was a 403 SignatureDoesNotMatch and a
#    space a malformed URL until keys were percent-encoded (2026-10-16, a4b83d)
oddkey="selftest odd+(1)&#%-$$.bin"
"$FS" send "$src" "$oddkey" >/dev/null 2>&1 && ok "odd name send" || bad "odd name send" "non-zero"
"$FS" ls 2>/dev/null | grep -qxF "$oddkey" && ok "odd name listed decoded" || bad "odd name listed decoded"
"$FS" recv "$oddkey" "$tmp/odd.bin" >/dev/null 2>&1 && ok "odd name recv verified" || bad "odd name recv verified"
cmp -s "$src" "$tmp/odd.bin" && ok "odd name bytes identical" || bad "odd name bytes identical"

echo "   passed=$pass failed=$fail"
[ "$fail" = 0 ]
