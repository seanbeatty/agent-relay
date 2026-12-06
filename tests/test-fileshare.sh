#!/usr/bin/env bash
# fileshare: the paths that matter are the failure paths. Credential-free.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
FS="$(cd "$(dirname "$0")/.." && pwd)/bin/fileshare"
pass=0; fail=0
ok() { printf "   PASS  %s\n" "$1"; pass=$((pass+1)); }
t() { # name, expected_exit, expected_substring, command...
  local name="$1" want="$2" needle="$3"; shift 3
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "$want" ] && printf '%s' "$out" | grep -qF "$needle"; then
    printf '   PASS  %-36s exit %s\n' "$name" "$rc"; pass=$((pass+1))
  else
    printf '   FAIL  %-36s exit %s (want %s), out: %.70s\n' "$name" "$rc" "$want" "$out"; fail=$((fail+1))
  fi
}
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

echo "== fileshare: usage and config guards"
t "no args -> usage"          2 "usage:"            "$FS"
t "unknown command"           1 "unknown command"   "$FS" frobnicate
t "--help exits 0"            0 "put <file>"        "$FS" --help
t "-h exits 0"                0 "put <file>"        "$FS" -h
t "help exits 0"              0 "put <file>"        "$FS" help
t "bogus cmd still exit 1"    1 "unknown command"   "$FS" --bogus
# --help must print to stdout (so it can be piped), and leave stderr empty
t "--help on stdout"          0 "usage:"            bash -c "[ -z \"\$(\"$FS\" --help 2>&1 >/dev/null)\" ] && \"$FS\" --help 2>/dev/null"

# missing config must name the file, not fail obscurely
FILESHARE_ENV="$tmp/nope.env" t "missing config names path" 1 "no config at" env FILESHARE_ENV="$tmp/nope.env" "$FS" ls

# a world-readable secrets file is refused, not warned about
printf 'R2_ACCOUNT_ID=a\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=d\n' > "$tmp/loose.env"
chmod 644 "$tmp/loose.env"
t "world-readable env refused" 1 "chmod 600" env FILESHARE_ENV="$tmp/loose.env" "$FS" ls

# an incomplete config names the missing variable
printf 'R2_ACCOUNT_ID=a\nR2_ACCESS_KEY_ID=b\n' > "$tmp/partial.env"; chmod 600 "$tmp/partial.env"
t "incomplete config names var"  1 "R2_SECRET_ACCESS_KEY is unset" env FILESHARE_ENV="$tmp/partial.env" "$FS" ls

# put of a nonexistent file fails before touching the network
printf 'R2_ACCOUNT_ID=a\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=d\n' > "$tmp/ok.env"; chmod 600 "$tmp/ok.env"
t "put missing file"          1 "no such file"      env FILESHARE_ENV="$tmp/ok.env" "$FS" put "$tmp/absent.txt"

echo "== fileshare: unreachable must not read as empty"
# Point at a host that cannot resolve. This is the 2026-09-06 failure class:
# 'ls' must exit non-zero and say unreachable, NOT print an empty listing.
printf 'R2_ACCOUNT_ID=invalid-nx\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=d\n' > "$tmp/nx.env"
chmod 600 "$tmp/nx.env"
out="$(env FILESHARE_ENV="$tmp/nx.env" "$FS" ls 2>&1)"; rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -qi "cannot reach R2"; then
  printf '   PASS  %-36s exit %s\n' "unreachable != empty" "$rc"; pass=$((pass+1))
else
  printf '   FAIL  %-36s exit %s, out: %.70s\n' "unreachable != empty" "$rc" "$out"; fail=$((fail+1))
fi
if printf '%s' "$out" | grep -q "is empty"; then
  printf '   FAIL  %-36s unreachable rendered as empty\n' "no false-empty"; fail=$((fail+1))
else
  printf '   PASS  %-36s\n' "no false-empty"; pass=$((pass+1))
fi

echo "== fileshare: object names are percent-encoded"
# Unencoded, a space made curl reject the URL (exit 3) before any network I/O,
# and '+' produced a SigV4 mismatch that R2 returns as 403. Encoded, the request
# is well-formed and reaches DNS, which fails on the nx host (curl exit 6).
odd="$tmp/a b+(c)&#%.txt"; printf 'x\n' > "$odd"
out="$(env FILESHARE_ENV="$tmp/nx.env" "$FS" send "$odd" 2>&1)"
if printf '%s' "$out" | grep -q "curl exit 3)"; then
  printf '   FAIL  %-36s URL still malformed: %.60s\n' "odd name -> well-formed URL" "$out"; fail=$((fail+1))
elif printf '%s' "$out" | grep -q "cannot reach R2"; then
  ok "odd name -> well-formed URL"
else
  printf '   FAIL  %-36s unexpected: %.60s\n' "odd name -> well-formed URL" "$out"; fail=$((fail+1))
fi

echo "== fileshare: the mode probe must work under BOTH stat dialects"
# GNU stat's -f is "filesystem status": it prints a dump to stdout and fails.
# A BSD-first probe concatenated that dump with the real mode, so the tool
# could not run on any non-Mac machine. Regression for 2026-09-08.
stub="$tmp/stubbin"; mkdir -p "$stub"
cat > "$stub/stat" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "-c" ] && [ "$2" = "%a" ]; then /usr/bin/stat -c "%a" "$3" 2>/dev/null || /usr/bin/stat -f "%Lp" "$3"; exit 0; fi
if [ "$1" = "-f" ]; then echo "  File: \"$3\"  ID: 6ff0ec31 Type: ext2/ext3"; echo "  Blocks: Total: 263940717"; exit 1; fi
exit 1
STUB
chmod +x "$stub/stat"
# a 600 file must be ACCEPTED under GNU-like stat (it used to die on the dump)
out="$(PATH="$stub:$PATH" FILESHARE_ENV="$tmp/ok.env" "$FS" ls 2>&1)"; rc=$?
if printf '%s' "$out" | grep -q "it holds a secret"; then
  bad="yes"; else bad=""; fi
if [ -z "$bad" ]; then ok "gnu-stat: 600 file accepted"; else
  printf '   FAIL  %-36s rejected a 600 file: %.60s\n' "gnu-stat: 600 file accepted" "$out"; fail=$((fail+1)); fi
# a 644 file must still be REJECTED under GNU-like stat
out="$(PATH="$stub:$PATH" FILESHARE_ENV="$tmp/loose.env" "$FS" ls 2>&1)"
if printf '%s' "$out" | grep -q "it holds a secret"; then
  ok "gnu-stat: 644 file still rejected"
else
  printf '   FAIL  %-36s did not reject 644\n' "gnu-stat: 644 file still rejected"; fail=$((fail+1)); fi

echo "== fileshare: digest survives backslash/newline names; Windows dirs stripped"
# GNU sha256sum prefixes the line with '\' (and escapes the name) when the PATH contains a
# backslash or newline. The shim below reproduces that, so hashing a path breaks and hashing
# stdin ("-") does not. A curl shim is an in-memory relay: no network, no real credentials.
sb="$tmp/shim"; mkdir -p "$sb" "$tmp/store"
real_hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; }
PATH_REAL="$PATH"
cat > "$sb/gnuhash" <<'SHIM'
#!/usr/bin/env bash
# GNU-style: [-a 256] [file]; stdin => "<d>  -"; odd path => "\<d>  <escaped name>"
[ "${1:-}" = "-a" ] && shift 2
if command -v /usr/bin/sha256sum >/dev/null 2>&1; then H=/usr/bin/sha256sum; else H="/usr/bin/shasum -a 256"; fi
if [ $# -ge 1 ]; then
  d="$($H < "$1" | cut -d' ' -f1)"; n="$1"
  case "$n" in
    *\\*|*$'\n'*) n="${n//\\/\\\\}"; n="${n//$'\n'/\\n}"; printf '\\%s  %s\n' "$d" "$n" ;;
    *) printf '%s  %s\n' "$d" "$n" ;;
  esac
else
  printf '%s  -\n' "$($H | cut -d' ' -f1)"
fi
SHIM
cp "$sb/gnuhash" "$sb/sha256sum"; cp "$sb/gnuhash" "$sb/shasum"
cat > "$sb/curl" <<'SHIM'
#!/usr/bin/env bash
# fake R2: objects in $FAKE_STORE/<key>, checksum metadata in <key>.meta
m=""; o=""; D=""; up=""; meta=""; url=""
while [ $# -gt 0 ]; do case "$1" in
  -X) m="$2"; shift 2;; -o) o="$2"; shift 2;; -D) D="$2"; shift 2;;
  --upload-file) up="$2"; shift 2;; -H) meta="${2#*: }"; shift 2;;
  --aws-sigv4|--user|-w) shift 2;; -sS|-I) shift;; *) url="$1"; shift;; esac; done
k="$FAKE_STORE/${url##*/}"
case "$m" in
  PUT) cp "$up" "$k"; printf '%s' "$meta" > "$k.meta";;
  HEAD|GET) [ -f "$k" ] || { printf '<Error/>' > "$o"; printf 404; exit 0; }
     [ -n "$D" ] && printf 'HTTP/1.1 200\r\nx-amz-meta-sha256: %s\r\n\r\n' "${FAKE_META-$(cat "$k.meta")}" > "$D"
     if [ "$m" = GET ]; then cp "$k" "$o"; [ -n "${FAKE_TAMPER:-}" ] && printf 'x' >> "$o"; else : > "$o"; fi;;
  DELETE) rm -f "$k" "$k.meta"; : > "$o";;
esac
printf 200
SHIM
chmod +x "$sb/gnuhash" "$sb/sha256sum" "$sb/shasum" "$sb/curl"
fenv="$tmp/fake.env"; printf 'R2_ACCOUNT_ID=a\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=d\n' > "$fenv"; chmod 600 "$fenv"
fs() { PATH="$sb:$PATH_REAL" FILESHARE_ENV="$fenv" FAKE_STORE="$tmp/store" "$@"; }
hex64() { printf '%s' "$1" | grep -Eq '^[0-9a-f]{64}$'; }
chk() { # name, condition-exit
  if [ "$2" = 0 ]; then ok "$1"; else printf '   FAIL  %-36s\n' "$1"; fail=$((fail+1)); fi; }

body="payload $$"; want="$(printf '%s\n' "$body" | real_hash | cut -d' ' -f1)"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) msys=1;; *) msys=0;; esac

if [ "$msys" = 0 ]; then
bsl="$tmp/we\\ird\\a.bin"; printf '%s\n' "$body" > "$bsl"
nl="$tmp/new
line.bin"; printf '%s\n' "$body" > "$nl"
fi

if [ "$msys" = 0 ]; then
# shim sanity: path hashing really would produce a backslash-prefixed line
pl="$(PATH="$sb:$PATH_REAL" sha256sum "$bsl")"
case "$pl" in '\'*) ok "shim: odd path -> backslash line";; *) chk "shim: odd path -> backslash line" 1;; esac

# send: backslash filename, default name strips the Windows dir
out="$(fs "$FS" send "$bsl" 2>&1)"; rc=$?
got="$(printf '%s\n' "$out" | sed -n 's/^ *sha256 //p')"
chk "send bslash name: exit 0" "$rc"
hex64 "$got" && [ "$got" = "$want" ]; chk "send bslash: digest 64hex == real" "$?"
case "$got" in *'\'*) chk "send bslash: no backslash in digest" 1;; *) ok "send bslash: no backslash in digest";; esac
printf '%s' "$out" | grep -q '^sent a\.bin '; chk "default name strips Windows dir" "$?"
[ "$(cat "$tmp/store/a.bin.meta")" = "$want" ]; chk "send stores clean checksum metadata" "$?"
else
  echo "   SKIP  backslash-name cases (msys: backslash is a path separator)"
fi

# default name for a plain / path is the basename
printf 'q\n' > "$tmp/plain.txt"
fs "$FS" send "$tmp/plain.txt" 2>&1 | grep -q '^sent plain\.txt '; chk "default name strips / dir" "$?"

if [ "$msys" = 0 ]; then
# send: newline filename (explicit object name)
out="$(fs "$FS" send "$nl" nl.bin 2>&1)"; rc=$?
got="$(printf '%s\n' "$out" | sed -n 's/^ *sha256 //p')"
[ "$rc" = 0 ] && hex64 "$got" && [ "$got" = "$want" ]; chk "send newline name: digest ok" "$?"
else
  echo "   SKIP  send newline name (msys: newline is illegal in NTFS names)"
fi

if [ "$msys" = 0 ]; then
# recv with a backslash TMPDIR (Windows-style mktemp path): matching hash accepted
bt="$tmp/t\\mp"; mkdir -p "$bt"; rm -f "$tmp/r.bin"
out="$(TMPDIR="$bt" fs "$FS" recv a.bin "$tmp/r.bin" 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q "VERIFIED"; chk "recv bslash TMPDIR: match accepted" "$?"
cmp -s "$tmp/r.bin" "$bsl"; chk "recv: bytes identical" "$?"
[ ! -e "$tmp/store/a.bin" ]; chk "recv: relay copy deleted after match" "$?"

else
  echo "   SKIP  recv bslash TMPDIR cases (msys: backslash is a path separator)"
fi

if [ "$msys" = 0 ]; then
# recv: tampered bytes rejected, remote kept
out="$(TMPDIR="$bt" FAKE_TAMPER=1 fs "$FS" recv nl.bin "$tmp/r2.bin" 2>&1)"; rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q "CHECKSUM MISMATCH"; chk "recv tampered: rejected (exit 1)" "$?"
[ -e "$tmp/store/nl.bin" ] && [ ! -e "$tmp/r2.bin" ]; chk "recv tampered: remote kept, no dest" "$?"
# recv: stored metadata carrying a leading backslash is a mismatch, not a pass
out="$(FAKE_META="\\$want" fs "$FS" recv nl.bin "$tmp/r3.bin" 2>&1)"; rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q "CHECKSUM MISMATCH"; chk "recv '\\digest' metadata: rejected" "$?"
# recv: clean match for the newline-sent object
out="$(TMPDIR="$bt" fs "$FS" recv nl.bin "$tmp/r4.bin" 2>&1)"; rc=$?
[ "$rc" = 0 ] && printf '%s' "$out" | grep -q "VERIFIED"; chk "recv newline-sent: match accepted" "$?"
else
  echo "   SKIP  recv newline-name cases (msys: newline is illegal in NTFS names)"
fi

echo "== fileshare: endpoint selection and default env path"
# FILESHARE_ENDPOINT needs no R2_ACCOUNT_ID; a bare host gets https://. A curl shim records the URL.
ep="$tmp/ep"; mkdir -p "$ep"
cat > "$ep/curl" <<'SHIM'
#!/usr/bin/env bash
for a in "$@"; do last="$a"; done
printf '%s\n' "$last" >> "$EP_LOG"; printf '<ListBucketResult></ListBucketResult>' > "$(printf '%s\n' "$@" | grep -A1 '^-o$' | tail -1)"; printf 200
SHIM
chmod +x "$ep/curl"
printf 'FILESHARE_ENDPOINT=s3.example.test:9000\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=bk\n' > "$tmp/ep.env"; chmod 600 "$tmp/ep.env"
EP_LOG="$tmp/ep.log" PATH="$ep:$PATH" FILESHARE_ENV="$tmp/ep.env" "$FS" ls >/dev/null 2>&1
grep -q '^https://s3.example.test:9000/bk?list-type=2$' "$tmp/ep.log" && ok "FILESHARE_ENDPOINT host:port -> https URL" || { printf '   FAIL  endpoint url: %s\n' "$(cat "$tmp/ep.log" 2>/dev/null)"; fail=$((fail+1)); }
printf 'R2_ACCOUNT_ID=acc1\nR2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=bk\n' > "$tmp/r2.env"; chmod 600 "$tmp/r2.env"
: > "$tmp/ep.log"; EP_LOG="$tmp/ep.log" PATH="$ep:$PATH" FILESHARE_ENV="$tmp/r2.env" "$FS" ls >/dev/null 2>&1
grep -q '^https://acc1.r2.cloudflarestorage.com/bk?list-type=2$' "$tmp/ep.log" && ok "R2_ACCOUNT_ID derives the R2 host" || { printf '   FAIL  r2 url: %s\n' "$(cat "$tmp/ep.log" 2>/dev/null)"; fail=$((fail+1)); }
printf 'R2_ACCESS_KEY_ID=b\nR2_SECRET_ACCESS_KEY=c\nR2_BUCKET=bk\n' > "$tmp/none.env"; chmod 600 "$tmp/none.env"
t "no endpoint and no account id" 1 "neither FILESHARE_ENDPOINT nor R2_ACCOUNT_ID" env FILESHARE_ENV="$tmp/none.env" "$FS" ls
# default path: $XDG_CONFIG_HOME/fileshare/env
mkdir -p "$tmp/xdg/fileshare"; cp "$tmp/r2.env" "$tmp/xdg/fileshare/env"
: > "$tmp/ep.log"; env -u FILESHARE_ENV XDG_CONFIG_HOME="$tmp/xdg" EP_LOG="$tmp/ep.log" PATH="$ep:$PATH" "$FS" ls >/dev/null 2>&1
grep -q 'acc1.r2' "$tmp/ep.log" && ok "default env path honours XDG_CONFIG_HOME" || { echo "   FAIL  XDG default path"; fail=$((fail+1)); }
t "default path named when missing" 1 "fileshare/env" env -u FILESHARE_ENV XDG_CONFIG_HOME="$tmp/nonexistent" "$FS" ls

echo "   passed=$pass failed=$fail"
[ "$fail" = 0 ]
