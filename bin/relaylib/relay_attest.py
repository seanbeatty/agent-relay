"""relay_attest -- an optional, caller-independent attestation carried in a message envelope.

Config `attest_cmd` (argv, run as a CHILD of `relay send`) prints one JSON object on stdout describing
whatever the host wants vouched for (relay itself assigns it no meaning). relay stores it in the envelope
field "attest". Nothing a caller types can set it: `relay send` has no flag for it and refuses `--attest`;
only the configured command's own output is kept. Unset = old behaviour, no field at all.

Delivery: only the relay-inbox BRIDGE path shows it, as ONE extra first line in front of the relay header:
    [relay-attest] {"v":1,"host":...,"at":...,"text":...,"prev":...,"sid":...,"uuid":...}
(prefix from config `attest_prefix`, default "[relay-attest] ", then one line of ASCII-only JSON, so it can never contain a newline). The courier path
(a model copies the text) adds nothing. The bridge is the only writer of that line; a message body can never
start with it because every body starts with the "[relay from" header.

SIGNING (optional HMAC-SHA256, see README "Attest"): with config attest_key_file (or an attest_keys entry for this
host) `relay send` signs, per destination, a canonical serialisation of the attest fields plus the message id,
the "to" and the target host plus a send-time stamp (signed_at). The receiving poller verifies with its own copy
of the key and writes the attest into the spool record only when the signature is valid, fresh (attest_max_age_s)
and not a replay (message id already seen); the bridge re-verifies before showing it, adding "sig_ok":true and
"signer". A missing or invalid signature means the attest is DROPPED: never shown, one log line says why.
Trust model: anyone holding the key can mint a valid attest, so the key is the credential; the bucket alone is not."""
import hashlib
import hmac
import json
import os
import subprocess
import sys
import time

from relaylib import config
from relaylib.relay_transport import NOWIN, STATE_DIR, host_name

LEGACY_PREFIX = "[sean-typed-remote] "   # legacy default: still stripped by readers for already-queued messages


def prefix():
    return config.attest_prefix()
KEEP = ("sid", "uuid", "ts", "text", "prev")
CAPS = {"sid": 80, "uuid": 80, "ts": 40, "text": 600, "prev": 400}


def _clean(v, cap):
    s = " ".join(str(v).split())
    return s if len(s) <= cap else s[:cap - 3] + "..."


def sanitize(obj):
    """Keep only the known string fields, capped and single-line. None when it is not a usable attest."""
    if not isinstance(obj, dict) or not obj.get("ts") or not obj.get("text"):
        return None
    return {k: _clean(obj.get(k, ""), CAPS[k]) for k in KEEP if isinstance(obj.get(k, ""), (str, int, float))}


def collect(warn=None):
    """Run config attest_cmd; the sanitized attest with this host stamped in, or None (not configured, or
    anything went wrong: a send is never blocked by it, but the reason goes to `warn`)."""
    config.attest_prefix()               # a bad attest_prefix is a loud config error even when attest_cmd is unset
    warn = warn or (lambda m: print("relay: " + m, file=sys.stderr))
    kp = config._key_path("attest_key_file")
    if kp and not os.path.exists(os.path.expanduser(config.expand(kp))):
        # A shared config can name a key this host has not been given yet: send without an attest (receivers
        # would drop it unsigned anyway) rather than failing every send. Too open or too short stays loud.
        warn(f"attest_key_file {kp} does not exist on this host; sending without attestation")
        return None
    config.attest_keys_check()           # a key file that is too open or too short is a loud config error
    cmd = config.attest_cmd()
    if not cmd:
        return None
    warn = warn or (lambda m: print("relay: " + m, file=sys.stderr))
    argv = [(sys.executable if a == "{python}" else config.expand(a)) for a in cmd]
    try:
        r = subprocess.run(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8",
                           errors="replace", timeout=config.attest_timeout_s(), creationflags=NOWIN)
    except Exception as e:
        warn(f"attest_cmd did not run ({type(e).__name__} {str(e)[:100]}); sending without attestation")
        return None
    out = (r.stdout or "").strip()
    if r.returncode != 0:
        warn(f"attest_cmd exit {r.returncode}; sending without attestation")
        return None
    if not out:
        return None                      # nothing to attest: the normal case when nobody typed recently
    try:
        a = sanitize(json.loads(out))
    except ValueError:
        a = None
    if a is None:
        warn("attest_cmd printed something that is not a usable attest; sending without attestation")
        return None
    a["host"] = host_name()              # the sender's own host name, never the command's claim
    if config.attest_key_for(a["host"]) is None:
        warn("no attest_key_file configured: receivers drop an unsigned attest, so sending without attestation")
        return None
    return a


ALG = "hmac-sha256"
SKEW_S = 300           # a signed_at this far in the receiver's future is not believed


def _canon(a, mid, to, thost):
    """The exact bytes that are signed: every attest field plus the message id, destination and target host."""
    d = {"v": 1, "host": str(a.get("host", "")), "id": str(mid), "to": str(to), "thost": str(thost),
         "signed_at": str(a.get("signed_at", ""))}
    for k in KEEP:
        d[k] = str(a.get(k, ""))
    return json.dumps(d, sort_keys=True, ensure_ascii=True, separators=(",", ":")).encode("ascii")


def _mac(key, a, mid, to, thost):
    return hmac.new(key, _canon(a, mid, to, thost), hashlib.sha256).hexdigest()


def sign(attest, mid, to, thost, now=None):
    """A copy of the attest signed for exactly this message id, destination and target host. Unchanged (no
    signature) when this host has no key."""
    key = config.attest_key_for(attest.get("host") or host_name())
    if key is None:
        return attest
    a = dict(attest)
    a["signed_at"] = str(int(now if now is not None else time.time()))
    a["alg"] = ALG
    a["sig"] = _mac(key, a, mid, to, thost)
    return a


def verify_sig(attest, mid, to, thost):
    """(ok, reason). Signature only: key present, algorithm, MAC equal. No clock or replay checks."""
    if not isinstance(attest, dict):
        return False, "no attest"
    sig = attest.get("sig")
    if not isinstance(sig, str) or not sig or attest.get("alg") != ALG or not attest.get("signed_at"):
        return False, "attest is not signed"
    try:
        key = config.attest_key_for(attest.get("host", ""))
    except config.ConfigError as e:
        return False, "key unusable: " + str(e)
    if key is None:
        return False, "no attest key configured on this host"
    if not hmac.compare_digest(sig, _mac(key, attest, mid, to, thost)):
        return False, "signature does not match (tampered, wrong key, or for another message/target)"
    return True, ""


def _seen_path():
    return os.path.join(STATE_DIR, "attest-seen.json")


def _load_seen():
    try:
        with open(_seen_path(), encoding="utf-8") as fh:
            d = json.load(fh)
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def accept(msg, now=None):
    """The poller's decision for one arriving envelope: (attest or None, reason, signer). Valid signature, fresh,
    and this (message id, target host) never accepted before; then it is recorded as seen. Otherwise None and
    the reason (the caller logs it; the attest is never shown)."""
    a = msg.get("attest")
    if not isinstance(a, dict):
        return None, "", ""
    now = now if now is not None else time.time()
    mid, to, thost = msg.get("id", ""), msg.get("to", ""), msg.get("host", "")
    ok, why = verify_sig(a, mid, to, thost)
    if not ok:
        return None, why, ""
    try:
        signed = float(a["signed_at"])
        max_age = config.attest_max_age_s()
    except (ValueError, config.ConfigError) as e:
        return None, "bad signed_at or attest_max_age_s: " + str(e), ""
    if now - signed > max_age:
        return None, "stale: signed %d s ago, over attest_max_age_s %g" % (now - signed, max_age), ""
    if signed - now > SKEW_S:
        return None, "signed_at is %d s in the future" % (signed - now), ""
    seen = _load_seen()
    k = "%s|%s" % (mid, thost)
    if k in seen:
        return None, "replay: message id %s was already accepted with an attest" % mid, ""
    seen = {x: t for x, t in seen.items() if isinstance(t, (int, float)) and now - t <= max_age + SKEW_S}
    seen[k] = signed
    os.makedirs(STATE_DIR, exist_ok=True)
    tmp = _seen_path() + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(seen, fh)
    os.replace(tmp, _seen_path())
    return a, "", str(a.get("host", ""))


def header(attest, sig_ok=False, signer=""):
    """The one header line for a delivered text. "" unless the attest was verified (sig_ok True): an unsigned or
    unverified attest is never shown."""
    a = sanitize(attest) if isinstance(attest, dict) else None
    if a is None or sig_ok is not True:
        return ""
    body = {"v": 1, "host": _clean((attest or {}).get("host", "?"), 80), "at": a["ts"], "text": a["text"],
            "prev": a.get("prev", ""), "sid": a.get("sid", ""), "uuid": a.get("uuid", ""),
            "sig_ok": True, "signer": _clean(signer, 80)}
    return prefix() + json.dumps(body, ensure_ascii=True, separators=(",", ":")) + "\n"
