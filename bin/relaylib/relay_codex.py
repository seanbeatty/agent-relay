"""relay <-> Codex: Codex as a real relay target and a real sender.

TO CODEX. `relay send <host> codex[:<label>] "text"` is a recognised target. The receiving poller does
not look for a Claude session: it moves the message from R2 into this host's Codex mailbox
(<dir>/inbox/<rid>.json) and writes the receipt `queued-for-codex` (no no-target notices). Codex runs
`relay inbox` / `relay inbox read <id>` / `relay inbox ack <id>` itself. read/ack write receipt events
(`read`) that the sender's `relay status <id>` shows.

FROM CODEX. Codex on the Mac runs workspace-write with the network off, so R2 is unreachable from its
shell. Sends and receipts therefore go into <dir>/outbox/*.json (a local write, which the sandbox allows)
and the host's poller (outside the sandbox) uploads them on its next pass. Outside a sandbox, the same
commands try R2 first and spool only when it is unreachable. Sender identity is `codex@<host>`;
from_sid is `codex[:label]` so `relay reply <id>` lands in the Codex mailbox.

<dir> = RELAY_CODEX_DIR, default ~/relay-codex (a place Codex's sandbox can write).
Wire format: the message JSON and receipts are the ordinary ones; nothing here changes their shape."""
import json
import os
import re
import sys
import time

from relaylib import fsx, validate
from relaylib.clock import id_stamp, now_iso_local_offset as now_iso
from relaylib.relay_poll import relay_text, write_receipt
from relaylib.relay_transport import Unreachable, canon_host, host_name, inbox_keys, log, store

_TARGET = re.compile(r"^codex(:[A-Za-z0-9._-]{1,40})?$", re.I)
_CODEX_ENV = ("CODEX_THREAD_ID", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED", "CODEX_CI", "RELAY_AS_CODEX")


def is_codex_target(to):
    return bool(_TARGET.match((to or "").strip()))


def in_codex():
    """True in a shell Codex started (it sets CODEX_* variables), and never in a Claude session."""
    return not os.environ.get("CLAUDE_CODE_SESSION_ID") and any(os.environ.get(v) for v in _CODEX_ENV)


def identity():
    """`codex` or `codex:<label>` (RELAY_CODEX_LABEL names this Codex session)."""
    label = re.sub(r"[^A-Za-z0-9._-]", "", os.environ.get("RELAY_CODEX_LABEL", ""))[:40]
    return "codex:" + label if label else "codex"


def spool_only():
    """No R2 attempt at all: the sandbox has no network, or the caller says so."""
    return os.environ.get("RELAY_SPOOL_ONLY") == "1" or os.environ.get("CODEX_SANDBOX_NETWORK_DISABLED") == "1"


def codex_dir():
    return os.path.expanduser(os.environ.get("RELAY_CODEX_DIR", "~/relay-codex"))


def _sub(*parts):
    return os.path.join(codex_dir(), *parts)


def _jsons(d):
    try:
        return sorted(f for f in os.listdir(d) if f.endswith(".json") and ".tmp." not in f)
    except OSError:
        return []


# ---------------------------------------------------------------- sender side (queue + spool)

def queue_one(st, msg):
    """The R2 writes for one per-host message: urgent marker (if urgent), inbox object, queued receipt.
    Shared by `relay send` and the outbox flush so both write identical objects."""
    if msg.get("urgent"):
        st.put(f"relay/urgent/{msg['rid']}.json", json.dumps(
            {"rid": msg["rid"], "id": msg["id"], "host": msg["host"], "to": msg["to"], "from": msg["from"],
             "text": msg["text"][:800], "sent_at": msg["sent_at"], "sent_epoch": msg["sent_epoch"],
             "escalate_after_min": msg["escalate_after_min"]}))
    st.put(f"relay/inbox/{msg['host']}/{msg['id']}.json", json.dumps(msg))
    write_receipt(st, msg, "queued", "in R2 inbox, waiting for the " + msg["host"] + " poller"
                  + (" (URGENT)" if msg.get("urgent") else ""))


def outbox_put(entry):
    name = id_stamp() + "-" + os.urandom(3).hex() + ".json"
    fsx.atomic_write(_sub("outbox", name), json.dumps(entry))
    return name


def outbox_ids():
    """Message ids still waiting in the outbox (for `relay status` from a sandbox)."""
    out = {}
    for f in _jsons(_sub("outbox")):
        e = fsx.read_json(_sub("outbox", f), {})
        for m in e.get("msgs") or []:
            out[m.get("id")] = ("send", m)
        if e.get("kind") == "receipt":
            out.setdefault(e["msg"].get("id"), ("receipt:" + e.get("status", "?"), e["msg"]))
    return out


def validate_entry(e):
    """An outbox entry is local, but a sandboxed Codex (or anything else that can write there) must not be able
    to upload forged envelopes. Raises InvalidEnvelope; strips any attest (Codex sends carry none)."""
    if not isinstance(e, dict) or e.get("kind") not in ("send", "receipt"):
        raise validate.InvalidEnvelope("not a send/receipt entry")
    if e["kind"] == "send":
        msgs = e.get("msgs")
        if not isinstance(msgs, list) or not msgs:
            raise validate.InvalidEnvelope("send entry has no msgs list")
        for m in msgs:
            validate.validate_envelope(m)
            validate.check_id(m.get("rid"), "rid")
            if not str(m.get("from") or "").startswith("codex@"):
                raise validate.InvalidEnvelope("a Codex send must be from codex@<host>")
            if not validate._is_num(m.get("sent_epoch")) or not isinstance(m.get("sent_at"), str):
                raise validate.InvalidEnvelope("sent_epoch/sent_at missing")
            if m.get("urgent") and not validate._is_num(m.get("escalate_after_min")):
                raise validate.InvalidEnvelope("urgent send without a numeric escalate_after_min")
            m.pop("attest", None)
        b = e.get("bcast")
        if b is not None:
            if not isinstance(b, dict):
                raise validate.InvalidEnvelope("bcast is not an object")
            validate.check_id(b.get("id"), "bcast id")
    else:
        validate.validate_envelope(e.get("msg"))
        if not is_codex_target(e["msg"].get("to")):
            raise validate.InvalidEnvelope("a Codex receipt is only for mail addressed to codex")
        if e.get("status") != "read" or not isinstance(e.get("detail"), str):
            raise validate.InvalidEnvelope("a Codex receipt may only report 'read' with a detail string")
    return e


def flush_outbox(st):
    """Upload what Codex spooled. Returns the number of entries sent. Each entry is validated and handled on its
    own: an invalid one is set aside as .bad (never uploaded) and a store error leaves one in place, neither stops
    the rest. An unreachable store propagates at once; any other store error is raised after the last entry."""
    n, first_err = 0, None
    for f in _jsons(_sub("outbox")):
        p = _sub("outbox", f)
        try:
            e = validate_entry(fsx.read_json(p, None))
        except validate.InvalidEnvelope as ex:
            os.replace(p, p + ".bad")
            log(f"codex outbox {f}: invalid ({str(ex)[:120]}), set aside as .bad")
            continue
        try:
            if e["kind"] == "send":
                if e.get("bcast"):
                    st.put(f"relay/broadcast/{e['bcast']['id']}.json", json.dumps(e["bcast"]))
                for m in e["msgs"]:
                    queue_one(st, m)
            else:
                write_receipt(st, e["msg"], e["status"], e["detail"], "codex", via="codex-mailbox")
        except Unreachable:
            raise
        except Exception as ex:
            log(f"codex outbox {f}: upload failed, left spooled ({type(ex).__name__} {str(ex)[:120]})")
            first_err = first_err or ex
            continue
        os.remove(p)
        n += 1
        log(f"codex outbox {f} uploaded ({e['kind']})")
    if first_err is not None:
        raise first_err
    return n


def try_flush():
    """Best effort from a CLI: upload now if the network allows it, else leave it for the poller."""
    if spool_only() or not _jsons(_sub("outbox")):
        return False
    try:
        flush_outbox(store())
        return True
    except Exception as e:      # Unreachable, a store error, anything: the entry stays spooled
        log(f"codex outbox flush from CLI deferred to the poller: {type(e).__name__} {str(e)[:120]}")
        return False


# ---------------------------------------------------------------- receiver side (mailbox)

def deliver_local(st, msg):
    """Poller: put one codex-addressed message in this host's mailbox and write `queued-for-codex`.
    The mailbox write comes first; the caller removes the R2 copy after."""
    validate.validate_envelope(msg)
    rid = msg.get("rid") or msg["id"]
    if not (os.path.exists(_sub("inbox", rid + ".json")) or os.path.exists(_sub("done", rid + ".json"))):
        dest = validate.contained(_sub("inbox", rid + ".json"), _sub("inbox"))
        fsx.atomic_write(dest, json.dumps(msg))    # a retry never resets read_at
    write_receipt(st, msg, "queued-for-codex",
                  f"in the {host_name()} Codex mailbox; waiting for Codex to run `relay inbox read {msg['id']}`",
                  "codex")


def ingest_r2(st, host):
    """Move codex-addressed messages still sitting in R2 for this host into the mailbox (what the
    poller does each pass; `relay inbox` does it too when the network is up and the poller is not)."""
    n = 0
    for k in inbox_keys(st, host):
        try:
            msg = json.loads(st.get(k) or "null")
        except Exception:
            continue
        if isinstance(msg, dict) and is_codex_target(msg.get("to")) and msg.get("id"):
            try:
                validate.validate_envelope(msg)
            except validate.InvalidEnvelope as e:      # the poller quarantines it; never write it to the mailbox
                log(f"codex ingest: {k[:100]!r} skipped: {e}")
                continue
            deliver_local(st, msg)
            st.rm(k)
            n += 1
    return n


def mailbox(target=None, folder="inbox"):
    """[(rid, msg)] oldest first; target `codex:x` shows messages to codex:x and to bare codex."""
    out = []
    for f in _jsons(_sub(folder)):
        m = fsx.read_json(_sub(folder, f), None)
        if not isinstance(m, dict):
            continue
        to = (m.get("to") or "").lower()
        if target and target.lower() != "codex" and to not in (target.lower(), "codex"):
            continue
        out.append((f[:-5], m))
    out.sort(key=lambda x: x[1].get("sent_epoch", 0))
    return out


def _find(q, target=None, folder="inbox"):
    hits = [(rid, m) for rid, m in mailbox(target, folder)
            if rid == q or rid.split(".")[0].split("~")[0] == q or rid.split(".")[0].endswith("-" + q)]
    return hits


def _die(msg, code=1):
    print(f"relay: {msg}", file=sys.stderr)
    sys.exit(code)


def _receipt(msg, status, detail):
    outbox_put({"kind": "receipt", "status": status, "detail": detail, "msg": msg, "at": now_iso()})


def cmd_inbox(args):
    """relay inbox [--target codex[:label]] [--host H] [--brief] [--json]
       relay inbox read <id> [--target T]      print the message, mark it read (sender's status shows READ)
       relay inbox ack <id> [--target T]       close it: out of the list (counts as read if not read yet)"""
    args = list(args)
    opts = {}
    for flag in ("--target", "--host"):
        if flag in args:
            i = args.index(flag)
            try:
                opts[flag] = args[i + 1]
            except IndexError:
                _die(f"{flag} needs a value", 2)
            args = args[:i] + args[i + 2:]
    brief, js = "--brief" in args, "--json" in args
    args = [a for a in args if a not in ("--brief", "--json")]
    target = opts.get("--target")
    if target and not is_codex_target(target):
        _die(f"inbox: only the codex target has a mailbox (got '{target}')", 2)
    host = canon_host(opts["--host"]) if "--host" in opts else host_name()
    sub = args[0] if args and args[0] in ("read", "ack") else None
    if sub and len(args) != 2:
        _die(f"usage: relay inbox {sub} <id>", 2)
    if args and not sub:
        _die("usage: relay inbox [--target codex[:label]] [--host H] [--json] | read <id> | ack <id>", 2)
    # --brief is the session-start line: offline, silent when empty, never slow
    if not brief and not spool_only() and host == host_name():
        try:
            ingest_r2(store(), host)
        except Exception as e:      # sandbox without network: the poller already filled the mailbox
            log(f"inbox: R2 ingest skipped: {type(e).__name__} {str(e)[:100]}")
    if host != host_name():
        return _list_remote(host, js)
    if sub:
        hits = _find(args[1], target)
        if not hits:
            _die(f"inbox {sub}: no message {args[1]} in the {host} Codex mailbox (`relay inbox` lists it)", 1)
        if len(hits) > 1:
            _die(f"inbox {sub}: {args[1]} matches {len(hits)} messages; use the full id", 1)
        rid, msg = hits[0]
        p = _sub("inbox", rid + ".json")
        first_read = not msg.get("read_at")
        if first_read:
            msg["read_at"] = now_iso()
            fsx.atomic_write(p, json.dumps(msg))
            _receipt(msg, "read", f"read by {identity()} via relay inbox on {host}")
        if sub == "read":
            print(relay_text(msg))
        else:
            os.makedirs(_sub("done"), exist_ok=True)
            os.replace(p, _sub("done", rid + ".json"))
            print(f"acked {rid}" + (" (marked read first)" if first_read else ""))
        if try_flush():
            print("receipt uploaded")
        elif _jsons(_sub("outbox")):
            print("receipt spooled: the poller uploads it (no network from here)")
        return 0
    msgs = mailbox(target)
    if brief:
        unread = sum(1 for _, m in msgs if not m.get("read_at"))
        if msgs:
            print(f"relay mail for Codex: {unread} unread of {len(msgs)} pending. "
                  f"List: relay inbox   Read: relay inbox read <id>   Close: relay inbox ack <id>")
        return 0
    if js:
        print(json.dumps([dict(m, rid=r) for r, m in msgs], indent=1))
        return 0
    if not msgs:
        print(f"(no pending Codex mail on {host})")
    for rid, m in msgs:
        flag = "read  " if m.get("read_at") else "UNREAD"
        print(f"{flag} {m.get('id')}  from {m.get('from')}  to {m.get('to')}  {m.get('sent_at')}  "
              f"{(m.get('text') or '').strip().splitlines()[0][:70] if m.get('text') else ''}")
    return 0


def _list_remote(host, js):
    """Another host's codex mail still in R2 (not yet moved to its mailbox). Listing only."""
    try:
        st = store()
        rows = []
        for k in inbox_keys(st, host):
            m = json.loads(st.get(k) or "{}")
            if is_codex_target(m.get("to")):
                rows.append(m)
    except Exception as e:
        _die(f"inbox --host {host}: cannot reach the store: {str(e)[:150]}", 3)
    if js:
        print(json.dumps(rows, indent=1))
    elif not rows:
        print(f"(no Codex mail waiting in R2 for {host})")
    for m in rows:
        print(f"R2     {m.get('id')}  from {m.get('from')}  to {m.get('to')}  {m.get('sent_at')}")
    return 0
