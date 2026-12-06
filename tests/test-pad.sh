#!/usr/bin/env bash
# pad: credential-free. A stub fileshare backed by a directory stands in for the bucket, and fake
# pbcopy/pbpaste stand in for the clipboard (so the real one is never touched).
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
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
mkdir -p "$tmp/bucket" "$tmp/fakebin"
cat > "$tmp/fileshare" <<'EOF'
#!/usr/bin/env bash
B="$(dirname "$0")/bucket"
case "$1" in
  put) cp "$2" "$B/$3" ;;
  get) [ -f "$B/$2" ] || exit 1; cp "$B/$2" "$3" ;;
  rm)  [ -f "$B/$2" ] || exit 1; rm "$B/$2" ;;
  check) echo ok ;;
  *) exit 2 ;;
esac
EOF
printf '#!/bin/sh\ncat > "$(dirname "$0")/../clip"\n' > "$tmp/fakebin/pbcopy"
printf '#!/bin/sh\ncat "$(dirname "$0")/../clip"\n' > "$tmp/fakebin/pbpaste"
chmod +x "$tmp/fileshare" "$tmp/fakebin/pbcopy" "$tmp/fakebin/pbpaste"
export PATH="$tmp/fakebin:$PATH" PAD_FILESHARE="$tmp/fileshare"
PAD() { bash "$ROOT/bin/pad" "$@"; }

t "copy from args"                   0 "pad: copied 12 bytes" PAD copy hello world
t "show prints the slot"             0 "hello world" PAD show
t "paste prints and fills clipboard" 0 "hello world" PAD paste
t "clipboard got the text"           0 "hello world" cat "$tmp/clip"
t "copy from stdin"                  0 "pad: copied" sh -c "echo from-stdin | bash '$ROOT/bin/pad' copy"
t "last write wins"                  0 "from-stdin" PAD show
t "credential-shaped text refused"   1 "looks like a credential" PAD copy "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
t "refusal left the slot alone"      0 "from-stdin" PAD show
t "--force overrides"                0 "pad: copied" PAD copy --force "ghp_abcdefghijklmnopqrstuvwxyz0123456789"
t "clear"                            0 "pad: cleared" PAD clear
t "empty slot is an error"           1 "slot empty or unreachable" PAD show
t "unknown command is usage"         2 "pad copy" PAD nonsense
t "missing fileshare fails loudly"   1 "fileshare not found" env PAD_FILESHARE="$tmp/nope" bash "$ROOT/bin/pad" show

echo "pad: $pass passed, $fail failed"
[ "$fail" = 0 ]
