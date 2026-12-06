#!/usr/bin/env bash
# store / fileshare correctness: ls pagination + prefix, UTF-8 percent-encoding on bash 3.2, not-found decided
# by HTTP status (exit 5), a failed receipt GET is never "empty history", recv never deletes a newer object,
# the secret stays off curl's argv, and the poller prunes old receipts. Credential-free: a stub curl over a
# directory, and a directory store.
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FS="$ROOT/bin/fileshare"
PY="$(command -v python3 || command -v python)"
BASH_BIN=/bin/bash; [ -x "$BASH_BIN" ] || BASH_BIN="$(command -v bash)"
pass=0; fail=0
ok() { printf '   PASS  %s\n' "$1"; pass=$((pass+1)); }
no() { printf '   FAIL  %s\n' "$1"; fail=$((fail+1)); }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1 (want [$3] got [$2])"; fi; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else no "$1 (wanted [$2] in: $(printf '%s' "$3" | head -c 300))"; fi; }
lacks() { if printf '%s' "$3" | grep -qF -- "$2"; then no "$1 (found [$2])"; else ok "$1"; fi; }
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/store" "$T/work" "$T/state"
cat > "$T/bin/curl" <<'XEOF'
#!/usr/bin/env bash
# stub curl over $STORE. Logs argv ($ARGV_LOG), the config read from stdin ($CFG_LOG), and "METHOD url" ($REQ_LOG).
printf '%s\n' "$*" >> "$ARGV_LOG"
method=GET; out=""; hdr=""; up=""; ifm=""; url=""; meta=""; cfg=0
while [ $# -gt 0 ]; do case "$1" in
  -X) method="$2"; shift 2;; -o) out="$2"; shift 2;; -D) hdr="$2"; shift 2;; -w|--aws-sigv4) shift 2;;
  --config) cfg=1; shift 2;; --upload-file) up="$2"; shift 2;;
  -H) case "$2" in If-Match:*) ifm="${2#*: }";; x-amz-meta-sha256:*) meta="${2#*: }";; esac; shift 2;;
  -sS|-I|--path-as-is) shift;; *) url="$1"; shift;; esac; done
[ "$cfg" = 1 ] && cat >> "$CFG_LOG"
printf '%s %s\n' "$method" "$url" >> "$REQ_LOG"
path="${url#https://*/}"; path="${path#bkt}"; path="${path#/}"; key="${path%%\?*}"; query=""; case "$path" in *\?*) query="${path#*\?}";; esac
fk="${key//\//__}"; f="$STORE/$fk"
etag_of() { printf '"%s"' "$(cksum < "$1" | cut -d' ' -f1)"; }
dec() { sed -e 's/%2B/+/g' -e 's/%2F/\//g' -e 's/%3D/=/g'; }
code=200
if [ -z "$key" ]; then                                   # listing
  prefix="$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^prefix=//p' | dec)"
  tok="$(printf '%s' "$query" | tr '&' '\n' | sed -n 's/^continuation-token=//p' | dec)"
  start=0; [ -n "$tok" ] && start="${tok##*=}"
  keys=(); for g in "$STORE"/*; do [ -f "$g" ] || continue; case "$g" in *.sha) continue;; esac
    k="$(basename "$g")"; k="${k//__//}"; case "$k" in "$prefix"*) keys+=("$k");; esac; done
  size="${STUB_PAGE_SIZE:-1000}"; end=$((start + size)); x="<ListBucketResult>"
  i=0; for k in "${keys[@]+"${keys[@]}"}"; do
    if [ $i -ge $start ] && [ $i -lt $end ]; then x="$x<Contents><Key>$k</Key><LastModified>${STUB_LM:-2026-11-22T10:00:00.000Z}</LastModified></Contents>"; fi; i=$((i+1)); done
  if [ $end -lt $i ]; then
    if [ "${STUB_NO_TOKEN:-}" = 1 ]; then x="$x<IsTruncated>true</IsTruncated>"
    else x="$x<IsTruncated>true</IsTruncated><NextContinuationToken>tok+/=$end</NextContinuationToken>"; fi
  else x="$x<IsTruncated>false</IsTruncated>"; fi
  printf '%s</ListBucketResult>' "$x" > "$out"; printf '%s' "$code"; exit 0
fi
if [ -n "${STUB_FORCE_CODE:-}" ]; then printf '%s' "${STUB_FORCE_BODY:-}" > "$out"; printf '%s' "$STUB_FORCE_CODE"; exit 0; fi
if [ "$method" = GET ] && [ -n "${STUB_GET_CODE:-}" ]; then printf '%s' "${STUB_GET_BODY:-}" > "$out"; printf '%s' "$STUB_GET_CODE"; exit 0; fi
case "$method" in
  PUT) cp "$up" "$f"; if [ -n "$meta" ]; then printf '%s' "$meta" > "$f.sha"; else rm -f "$f.sha"; fi; : > "$out";;
  GET|HEAD) if [ -f "$f" ]; then
      if [ "$method" = GET ]; then cp "$f" "$out"; else : > "$out"; fi
      [ -n "$hdr" ] && { printf 'HTTP/2 200\r\nETag: %s\r\n' "$(etag_of "$f")"; [ -f "$f.sha" ] && printf 'x-amz-meta-sha256: %s\r\n' "$(cat "$f.sha")"; } > "$hdr"
      if [ "${STUB_SWAP_AFTER:-}" = "$method" ]; then printf 'NEWER UPLOAD\n' > "$f"; printf '%s' "$(shasum -a 256 < "$f" | cut -d' ' -f1)" > "$f.sha"; fi
    else printf '<Error><Code>NoSuchKey</Code></Error>' > "$out"; code=404; fi;;
  DELETE)
    if [ "${STUB_IFMATCH:-ok}" = 501 ] && [ -n "$ifm" ]; then printf '<Error><Code>NotImplemented</Code></Error>' > "$out"; printf 501; exit 0; fi
    if [ "${STUB_IFMATCH:-ok}" != ignore ] && [ -n "$ifm" ] && [ -f "$f" ] && [ "$ifm" != "$(etag_of "$f")" ]; then
      printf '<Error><Code>PreconditionFailed</Code></Error>' > "$out"; printf 412; exit 0; fi
    rm -f "$f" "$f.sha"; code=204; : > "$out";;
esac
printf '%s' "$code"
XEOF
chmod +x "$T/bin/curl"
export PATH="$T/bin:$PATH" STORE="$T/store" ARGV_LOG="$T/argv.log" CFG_LOG="$T/cfg.log" REQ_LOG="$T/req.log"
SECRET='s3cr3t"with\back+slash'
printf 'R2_ACCOUNT_ID=acct\nR2_ACCESS_KEY_ID=AKIAFAKE0\nR2_BUCKET=bkt\nR2_SECRET_ACCESS_KEY='"'"'%s'"'"'\n' "$SECRET" > "$T/ok.env"; chmod 600 "$T/ok.env"
export FILESHARE_ENV="$T/ok.env"
run() { OUT="$("$BASH_BIN" "$FS" "$@" 2>&1)"; RC=$?; }
reset() { : > "$ARGV_LOG"; : > "$CFG_LOG"; : > "$REQ_LOG"; }
cd "$T/work"; printf 'hello\n' > a.txt

echo "== the secret is never on curl's command line"
reset; run put a.txt plain.txt
eq "put ok" "$RC" 0
lacks "argv has no secret key" "s3cr3t" "$(cat "$ARGV_LOG")"
lacks "argv has no access key id" "AKIAFAKE0" "$(cat "$ARGV_LOG")"
lacks "argv has no --user" "--user" "$(cat "$ARGV_LOG")"
has "argv names --config -" "--config -" "$(cat "$ARGV_LOG")"
has "config on stdin carries the credentials, escaped" 'user = "AKIAFAKE0:s3cr3t\"with\\back+slash"' "$(cat "$CFG_LOG")"

echo "== urlenc encodes UTF-8 bytes (test shell: $BASH_BIN)"
reset; run put a.txt 'relay/é-世.json'
eq "unicode put ok" "$RC" 0
has "e-acute and CJK are percent-encoded bytes" 'relay/%C3%A9-%E4%B8%96.json' "$(cat "$REQ_LOG")"
reset; run put a.txt 'relay/a b+c#d.json'
has "space, plus and hash encoded" 'relay/a%20b%2Bc%23d.json' "$(cat "$REQ_LOG")"

echo "== ls follows continuation tokens and takes a prefix"
rm -f "$STORE"/*
for i in 1 2 3 4 5; do printf x > "$STORE/relay__receipts__r$i.json"; done
printf x > "$STORE/relay__inbox__h__m1.json"
reset; STUB_PAGE_SIZE=2 run ls
eq "ls rc" "$RC" 0
eq "ls returns all 6 keys across pages" "$(printf '%s\n' "$OUT" | grep -c '^relay/')" 6
has "second page request carries the encoded token" 'continuation-token=tok%2B%2F%3D2' "$(cat "$REQ_LOG")"
eq "three pages requested" "$(grep -c 'list-type=2' "$REQ_LOG")" 3
reset; STUB_PAGE_SIZE=2 run ls relay/receipts/
eq "prefix ls rc" "$RC" 0
eq "prefix ls returns the 5 receipts only" "$(printf '%s\n' "$OUT" | grep -c '^relay/receipts/')" 5
lacks "prefix ls omits other prefixes" "relay/inbox" "$OUT"
has "prefix goes to the store, encoded" 'prefix=relay%2Freceipts%2F' "$(cat "$REQ_LOG")"
run ls relay/nothing/
has "empty prefix says so (not 'unreachable')" "no objects under prefix relay/nothing/" "$OUT"
STUB_PAGE_SIZE=2 STUB_NO_TOKEN=1 run ls
eq "truncated page with no token fails" "$RC" 1
has "...and says why" "no continuation token" "$OUT"
run ls --long relay/receipts/
has "ls --long adds LastModified after a TAB" "$(printf 'relay/receipts/r1.json\t2026-11-22T10:00:00.000Z')" "$OUT"

echo "== not-found is the HTTP status (exit 5), never message text"
rm -f "$STORE"/*
run get absent.json out.json;             eq "404 NoSuchKey get -> exit 5" "$RC" 5
STUB_FORCE_CODE=404 STUB_FORCE_BODY='<Error><Code>NoSuchKey</Code></Error>' run rm absent.json; eq "404 rm -> exit 5" "$RC" 5
STUB_FORCE_CODE=404 STUB_FORCE_BODY='<Error><Code>NoSuchBucket</Code></Error>' run get absent.json out.json
eq "404 NoSuchBucket is an ordinary failure (1)" "$RC" 1
STUB_FORCE_CODE=500 STUB_FORCE_BODY='<Error><Message>upstream said 404 somewhere</Message></Error>' run get x404y.json out.json
eq "500 whose body says 404 is exit 1, not 5" "$RC" 1
STUB_FORCE_CODE=403 run get absent.json out.json;  eq "403 is exit 1" "$RC" 1

echo "== relay store: a 404 in the key or the error text is not 'not found'; a failed receipt GET is not empty history"
pyrun() { PYTHONPATH="$ROOT/bin" RELAY_STATE_DIR="$T/state" RELAY_FILESHARE="$FS" "$PY" -c "$1" 2>&1; }
rm -f "$STORE"/*; reset
OUT="$(STUB_FORCE_CODE=500 pyrun '
from relaylib.relay_transport import R2Store
try:
    print("GOT", R2Store().get("relay/receipts/x404y.json"))
except Exception as e:
    print("RAISED", type(e).__name__)
')"
has "an id containing 404 plus a 500 raises, not None" "RAISED" "$OUT"
OUT="$(pyrun '
from relaylib.relay_transport import R2Store
print("GOT", R2Store().get("relay/receipts/never.json"))
')"
has "a real 404 is None" "GOT None" "$OUT"
rm -f "$STORE"/*
printf '{"id":"m1","status":"queued","events":[{"status":"queued"},{"status":"delivered"}]}' > "$STORE/relay__receipts__m1.json"
reset
OUT="$(STUB_GET_CODE=500 pyrun '
from relaylib import relay_poll
from relaylib.relay_transport import R2Store
try:
    relay_poll.write_receipt(R2Store(), {"id": "m1", "to": "x", "host": "h"}, "read", "d")
    print("WROTE")
except Exception as e:
    print("RAISED", type(e).__name__)
')"
has "write_receipt raises when the history GET errors" "RAISED" "$OUT"
lacks "...and no PUT was sent" "PUT " "$(cat "$REQ_LOG")"
has "earlier events are intact" '"delivered"' "$(cat "$STORE/relay__receipts__m1.json")"
reset
OUT="$(pyrun '
from relaylib import relay_poll
from relaylib.relay_transport import R2Store
relay_poll.write_receipt(R2Store(), {"id": "m1", "to": "x", "host": "h"}, "read", "d")
print("WROTE")
')"
has "a healthy GET appends to the history" "WROTE" "$OUT"
eq "history now has 3 events" "$("$PY" -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["events"]))' "$STORE/relay__receipts__m1.json")" 3
OUT="$(pyrun '
from relaylib import relay_poll
from relaylib.relay_transport import R2Store
relay_poll.write_receipt(R2Store(), {"id": "fresh", "to": "x", "host": "h"}, "queued", "d")
print("WROTE")
')"
has "a genuine 404 starts a new history" "WROTE" "$OUT"

echo "== recv never deletes a newer object"
rm -f "$STORE"/*; reset
run send a.txt obj.txt;                    eq "send ok" "$RC" 0
STUB_SWAP_AFTER=GET run recv obj.txt got1.txt
eq "replaced between GET and the delete: exit 6" "$RC" 6
has "...says the object changed" "CHANGED" "$OUT"
[ "$(cat "$STORE/obj.txt" 2>/dev/null)" = "NEWER UPLOAD" ] && ok "...the newer upload is still there" || no "newer upload was deleted"
eq "the downloaded (verified) bytes were saved" "$(cat got1.txt)" "hello"
rm -f "$STORE"/*; run send a.txt obj.txt >/dev/null
STUB_SWAP_AFTER=HEAD run recv obj.txt got2.txt
eq "replaced between the pre-delete HEAD and DELETE: If-Match gives 412 -> exit 6" "$RC" 6
[ "$(cat "$STORE/obj.txt" 2>/dev/null)" = "NEWER UPLOAD" ] && ok "...newer upload kept (conditional delete)" || no "newer upload deleted despite If-Match"
rm -f "$STORE"/*; run send a.txt obj.txt >/dev/null
STUB_IFMATCH=501 run recv obj.txt got3.txt
eq "a store that rejects If-Match still gets the plain delete" "$RC" 0
[ -e "$STORE/obj.txt" ] && no "object not deleted after 501 fallback" || ok "...and the object is gone"
rm -f "$STORE"/*; run send a.txt obj.txt >/dev/null; reset
run recv obj.txt got4.txt
eq "normal recv rc" "$RC" 0; has "normal recv deletes" "remote copy deleted" "$OUT"
has "the delete was conditional" "If-Match" "$(cat "$ARGV_LOG")"
has "a HEAD preceded the delete" "HEAD " "$(cat "$REQ_LOG")"

echo "== poller prunes old receipts and markers"
S2="$T/pstore"; mkdir -p "$S2/relay/receipts" "$S2/relay/urgent" "$S2/relay/urgent-done" "$S2/relay/heartbeat" "$S2/relay/inbox/testhost" "$T/pstate"
printf '{}' > "$S2/relay/receipts/old.json"; printf '{}' > "$S2/relay/receipts/new.json"
printf '{}' > "$S2/relay/urgent-done/oldu.json"; printf '{}' > "$S2/relay/heartbeat/ancient.json"
touch -t 202001010000 "$S2/relay/receipts/old.json" "$S2/relay/urgent-done/oldu.json" "$S2/relay/heartbeat/ancient.json"
printf '{}' > "$T/prune-config.json"
penv() { env RELAY_STORE="dir:$S2" RELAY_STATE_DIR="$T/pstate" RELAY_HOST=testhost RELAY_CONFIG="$T/prune-config.json" RELAY_SESSIONS_DIR="$T/nosess" XDG_CONFIG_HOME="$T/xdg" "$@" "$PY" "$ROOT/bin/relay" poll --once </dev/null; }
penv >/dev/null 2>&1
[ ! -e "$S2/relay/receipts/old.json" ] && ok "an old receipt is removed (default 14 days)" || no "old receipt kept"
[ ! -e "$S2/relay/urgent-done/oldu.json" ] && ok "an old urgent-done marker is removed" || no "old marker kept"
[ -e "$S2/relay/receipts/new.json" ] && ok "a fresh receipt is kept" || no "fresh receipt removed"
[ -e "$S2/relay/heartbeat/ancient.json" ] && ok "heartbeats are never pruned" || no "heartbeat pruned"
printf '{}' > "$S2/relay/receipts/old2.json"; touch -t 202001010000 "$S2/relay/receipts/old2.json"
penv >/dev/null 2>&1
[ -e "$S2/relay/receipts/old2.json" ] && ok "pruning is rate-limited (second pass within the hour does nothing)" || no "pruned again inside the hour"
penv RELAY_PRUNE_EVERY_S=0 >/dev/null 2>&1
[ ! -e "$S2/relay/receipts/old2.json" ] && ok "...and runs again once the interval has passed" || no "never ran again"
printf '{"prune_days":0}' > "$T/prune-config.json"
printf '{}' > "$S2/relay/receipts/old3.json"; touch -t 202001010000 "$S2/relay/receipts/old3.json"
penv RELAY_PRUNE_EVERY_S=0 >/dev/null 2>&1
[ -e "$S2/relay/receipts/old3.json" ] && ok "prune_days 0 disables pruning" || no "pruned with prune_days 0"
printf '{"prune_days":"x"}' > "$T/prune-config.json"
penv RELAY_PRUNE_EVERY_S=0 >/dev/null 2>&1; has "a bad prune_days is logged as a config error, not silence" "prune_days" "$(cat "$T/pstate/relay.log")"

echo "== pruning through the R2 store: ls --long timestamps decide, DELETE per old object"
rm -f "$STORE"/*; reset
printf '{}' > "$STORE/relay__receipts__a.json"; printf '{}' > "$STORE/relay__receipts__b.json"
rm -f "$T/pstate/prune.json"; printf '{}' > "$T/prune-config.json"
prune_r2() { STUB_LM="$1" PYTHONPATH="$ROOT/bin" RELAY_STATE_DIR="$T/pstate" RELAY_FILESHARE="$FS" RELAY_CONFIG="$T/prune-config.json" "$PY" -c '
from relaylib import relay_poll
from relaylib.relay_transport import R2Store
print("PRUNED", relay_poll.prune_old(R2Store(), "h"))
' 2>&1; }
OUT="$(prune_r2 2020-01-01T00:00:00.000Z)"
has "two old receipts pruned through fileshare" "PRUNED 2" "$OUT"
[ ! -e "$STORE/relay__receipts__a.json" ] && ok "...they are deleted in the store" || no "R2 receipt not deleted"
printf '{}' > "$STORE/relay__receipts__c.json"; rm -f "$T/pstate/prune.json"
OUT="$(prune_r2 2099-01-01T00:00:00.000Z)"
has "a recent LastModified is not pruned" "PRUNED 0" "$OUT"

echo "store: pass=$pass fail=$fail"
[ "$fail" = 0 ]
