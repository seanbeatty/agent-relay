#!/usr/bin/env bash
# bin/fileshare against a fake R2 (a stub `curl` over a directory): the send/recv checksum
# relay, the refusal paths, error rendering and name handling. test-fileshare.sh covers only
# usage/config guards and the unreachable case; 7 of 14 sampled mutants survived it
# (zero-byte 200 accepted, default object name, error-body rendering, ...).
# Hermetic: no network, no credentials (dummy env file), nothing outside a mktemp dir.
# hermetic: drop inherited CLAUDE_*/RELAY_*/CODEX_* env (shared helper)
. "$(dirname "$0")/lib/scrub-env.sh"
cd "$(dirname "$0")/.." || exit 1
FS="$PWD/bin/fileshare"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/store" "$T/work"
cat > "$T/bin/curl" <<'EOF2'
#!/usr/bin/env bash
# fake curl for fileshare: object store = $STORE/<key>, metadata sha = $STORE/<key>.sha
method=GET; out=""; hdr=""; up=""; meta=""; url=""
while [ $# -gt 0 ]; do case "$1" in
  -X) method="$2"; shift 2;; -o) out="$2"; shift 2;; -D) hdr="$2"; shift 2;; -w) shift 2;;
  --aws-sigv4|--user) shift 2;; --upload-file) up="$2"; shift 2;;
  -H) case "$2" in x-amz-meta-sha256:*) meta="${2#*: }";; esac; shift 2;; -sS|-I) shift;; *) url="$1"; shift;; esac; done
[ -n "${STUB_CURL_FAIL:-}" ] && { echo "curl: (6) Could not resolve host" >&2; exit "$STUB_CURL_FAIL"; }
path="${url#https://*/}"; path="${path#bkt}"; path="${path#/}"; key="${path%%\?*}"; fk="${key//\//__}"
code=200
emit() { printf '%s' "$2" > "$out"; code="$1"; }
if [ -n "${STUB_FORCE_CODE:-}" ]; then emit "$STUB_FORCE_CODE" "${STUB_FORCE_BODY:-}"; printf '%s' "$code"; exit 0; fi
case "$method:$key" in
  GET:|GET:\?*) emit 200 "$(printf '<ListBucketResult>')"
     list="<ListBucketResult>"; for f in "$STORE"/*; do [ -f "$f" ] || continue; case "$f" in *.sha) continue;; esac
       k="$(basename "$f")"; k="${k//__//}"; list="$list<Contents><Key>${STUB_KEY_ESCAPE:+x&amp;}$k</Key></Contents>"; done
     printf '%s</ListBucketResult>' "$list" > "$out"; [ "${STUB_EMPTY_LIST:-}" = 1 ] && printf '<ListBucketResult></ListBucketResult>' > "$out";;
  PUT:*) cp "$up" "$STORE/$fk"; if [ -n "$meta" ] && [ "${STUB_DROP_META:-}" != 1 ]; then printf '%s' "$meta" > "$STORE/$fk.sha"; else rm -f "$STORE/$fk.sha"; fi; : > "$out";;
  GET:*|HEAD:*) if [ -f "$STORE/$fk" ]; then
       if [ "$method" = GET ]; then if [ "${STUB_ZERO_BODY:-}" = 1 ]; then : > "$out"; else cp "$STORE/$fk" "$out"; fi; else : > "$out"; fi
       if [ -n "$hdr" ]; then { echo "HTTP/2 200"; [ -f "$STORE/$fk.sha" ] && printf 'x-amz-meta-sha256: %s\r\n' "$(cat "$STORE/$fk.sha")"; } > "$hdr"; fi
     else emit 404 '<Error><Code>NoSuchKey</Code></Error>'; fi;;
  DELETE:*) rm -f "$STORE/$fk" "$STORE/$fk.sha"; code=204; : > "$out";;
esac
printf '%s' "$code"
EOF2
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" STORE="$T/store"
printf 'R2_ACCOUNT_ID=acct\nR2_ACCESS_KEY_ID=AKIAFAKE0\nR2_SECRET_ACCESS_KEY=dummy\nR2_BUCKET=bkt\n' > "$T/ok.env"; chmod 600 "$T/ok.env"
export FILESHARE_ENV="$T/ok.env"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { case "$2" in *"$3"*) ok;; *) bad "$1: wanted [$3] in [$(printf '%s' "$2" | tr '\n' '|' | cut -c1-240)]";; esac; }
lacks(){ case "$2" in *"$3"*) bad "$1: did not want [$3] in [$2]";; *) ok;; esac; }
run() { OUT="$("$FS" "$@" 2>&1)"; RC=$?; }

cd "$T/work"
printf 'hello relay\n' > a.txt
echo "== send/recv round trip"
run send a.txt;                           eq send-rc "$RC" 0; has send-sha "$OUT" "recv it with: fileshare recv a.txt"
run recv a.txt out.txt;                   eq recv-rc "$RC" 0; has recv-verified "$OUT" "VERIFIED"; has recv-deleted "$OUT" "remote copy deleted"
eq recv-bytes "$(cat out.txt)" "hello relay"
[ -e "$STORE/a.txt" ] && bad relay-copy-removed "remote copy still present" || ok

echo "== tampered object: mismatch keeps the remote copy and writes no dest"
run send a.txt >/dev/null; printf 'tampered\n' > "$STORE/a.txt"
run recv a.txt bad.txt;                   eq mismatch-rc "$RC" 1; has mismatch-msg "$OUT" "CHECKSUM MISMATCH"; has mismatch-kept "$OUT" "remote copy is NOT deleted"
[ -e bad.txt ] && bad mismatch-no-dest "dest written" || ok
[ -e "$STORE/a.txt" ] && ok || bad mismatch-remote-kept "remote deleted"
rm -f "$STORE/a.txt" "$STORE/a.txt.sha"

echo "== object with no checksum (put): recv keeps remote, exit 4"
run put a.txt;                            eq put-rc "$RC" 0
run recv a.txt nosum.txt;                 eq nosum-rc "$RC" 4; has nosum-msg "$OUT" "NOT deleting the remote copy"
eq nosum-dest "$(cat nosum.txt)" "hello relay"
[ -e "$STORE/a.txt" ] && ok || bad nosum-remote-kept "deleted"

echo "== send refuses a transfer whose stored checksum cannot be read back"
STUB_DROP_META=1 run send a.txt;          eq dropmeta-rc "$RC" 1; has dropmeta-msg "$OUT" "not trusting this transfer"

echo "== get: a 200 with zero bytes is not success"
STUB_ZERO_BODY=1 run get a.txt z.txt;     eq zero-rc "$RC" 1; has zero-msg "$OUT" "zero bytes written"
[ -e z.txt ] && bad zero-no-dest "dest written" || ok
run get a.txt g.txt;                      eq get-rc "$RC" 0; eq get-bytes "$(cat g.txt)" "hello relay"

echo "== object names"
mkdir -p sub; printf 'x' > sub/inner.txt
run put sub/inner.txt;                    has put-basename "$OUT" "put inner.txt ("; [ -f "$STORE/inner.txt" ] && ok || bad put-key "no inner.txt key"
cp a.txt 'win\dir\file.txt'
run put 'win\dir\file.txt';               has put-backslash "$OUT" "put file.txt ("
run put a.txt custom.name;                has put-explicit "$OUT" "put custom.name ("; [ -f "$STORE/custom.name" ] && ok || bad put-explicit-key "no custom.name key"
run send sub/inner.txt chosen.bin;        has send-explicit "$OUT" "sent chosen.bin ("

echo "== recv into a directory: file lands under the object's own name"
mkdir -p dd/sub sub2
put_one() { printf 'dir test\n' > dt.txt; run send dt.txt >/dev/null; }
run_in() { OUT="$(cd "$1" && shift && "$FS" "$@" 2>&1)"; RC=$?; }
rm -f dd/dt.txt; put_one
run_in dd recv dt.txt . ; eq dotdest-rc "$RC" 0; has dotdest-deleted "$OUT" "remote copy deleted"
eq dotdest-bytes "$(cat dd/dt.txt 2>/dev/null)" "dir test"
[ "$(ls dd | grep -c '^tmp\.')" = 0 ] && ok || bad dotdest-no-tmpname "random name present"
[ -e "$STORE/dt.txt" ] && bad dotdest-remote-gone "remote still present" || ok
put_one; run recv dt.txt sub2/;           eq slashdest-rc "$RC" 0; eq slashdest-bytes "$(cat sub2/dt.txt 2>/dev/null)" "dir test"
[ -e "$STORE/dt.txt" ] && bad slashdest-remote-gone "remote still present" || ok
put_one; run recv dt.txt sub2;            eq existdir-rc "$RC" 0; eq existdir-bytes "$(cat sub2/dt.txt 2>/dev/null)" "dir test"
put_one; run recv dt.txt explicit.bin;    eq explicit-rc "$RC" 0; eq explicit-bytes "$(cat explicit.bin)" "dir test"
rm -f dt.txt; put_one; rm -f dt.txt; run recv dt.txt; eq nodest-rc "$RC" 0; eq nodest-bytes "$(cat dt.txt 2>/dev/null)" "dir test"
echo "-- final path is a directory: refuse, keep remote"
put_one; mkdir -p dd2/dt.txt; run_in dd2 recv dt.txt . ; [ "$RC" != 0 ] && ok || bad dirclash-rc "rc was 0"
[ -e "$STORE/dt.txt" ] && ok || bad dirclash-remote-kept "remote deleted"
put_one; run recv dt.txt nosuchdir/;      [ "$RC" != 0 ] && ok || bad nodir-rc "rc was 0"
[ -e "$STORE/dt.txt" ] && ok || bad nodir-remote-kept "remote deleted"
rm -f "$STORE"/dt.txt "$STORE"/dt.txt.sha

echo "== error rendering"
STUB_FORCE_CODE=500 STUB_FORCE_BODY="kaboom internals" run ls
eq e500-rc "$RC" 1; has e500-body "$OUT" "HTTP 500 -- kaboom internals"
STUB_FORCE_CODE=500 STUB_FORCE_BODY="" run ls
has e500-nobody "$OUT" "ls: HTTP 500"; lacks e500-nobody-dash "$OUT" "HTTP 500 --"
STUB_FORCE_CODE=403 STUB_FORCE_BODY="<Error><Code>SignatureDoesNotMatch</Code></Error>" run ls
has e403-sig "$OUT" "403 SignatureDoesNotMatch -- wrong secret key"
STUB_FORCE_CODE=403 STUB_FORCE_BODY="" run ls;                has e403-empty "$OUT" "403 denied (no reason in body)"
STUB_FORCE_CODE=403 STUB_FORCE_BODY="<Error><Code>AccessDenied</Code></Error>" run ls
has e403-other "$OUT" "403 AccessDenied -- the token may lack Object Read/Write on 'bkt'"
run get missing.txt;                      eq e404-rc "$RC" 5; has e404-msg "$OUT" "404 -- bucket 'bkt' or object not found"
STUB_CURL_FAIL=6 run get a.txt;           eq curlfail-get-rc "$RC" 3; has curlfail-msg "$OUT" "cannot reach R2/S3 endpoint (curl exit 6)"
STUB_CURL_FAIL=6 run send a.txt;          eq curlfail-send-rc "$RC" 3
STUB_CURL_FAIL=6 run rm a.txt;            eq curlfail-rm-rc "$RC" 3
STUB_FORCE_CODE="" run rm a.txt;          eq rm-rc "$RC" 0; has rm-msg "$OUT" "rm a.txt"

echo "== ls"
rm -f "$STORE"/*
run ls;                                   eq ls-empty-rc "$RC" 0; has ls-empty "$OUT" "(bucket bkt is empty -- reached it, HTTP 200)"
printf 'q' > "$STORE/one.txt"; printf 'q' > "$STORE/two.txt"
run ls;                                   has ls-keys "$OUT" "one.txt"; has ls-keys2 "$OUT" "two.txt"; lacks ls-not-empty "$OUT" "is empty"
STUB_KEY_ESCAPE=1 run ls;                 has ls-unescape "$OUT" "x&one.txt"; lacks ls-no-entity "$OUT" "&amp;"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
