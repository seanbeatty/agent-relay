"""Untrusted input at ingest: one validator for every point where a bucket envelope, a Codex outbox
entry, a receipt key or a store key enters. Stdlib only.

An id/rid ends up as a file name (bridge spool, Codex mailbox, dead letter) and as a store key
(receipts, urgent markers), so it must be a plain token: no "/", no "..", no control characters.
"""
import os
import re

ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9T.~_-]{0,127}$")
_BAD_CHARS = re.compile("[\x00-\x1f\x7f-\x9f" + chr(0x2028) + chr(0x2029) + "\\]]")


class InvalidEnvelope(ValueError):
    """The object is not a usable relay message; the text is the reason (it goes in the dead letter)."""


def valid_id(x):
    return isinstance(x, str) and bool(ID_RE.match(x)) and ".." not in x


def check_id(x, what="id"):
    if not valid_id(x):
        raise InvalidEnvelope(f"{what} {str(x)[:60]!r} is not a plain token ([A-Za-z0-9][A-Za-z0-9T.~_-]*, no '..')")
    return x


def _is_num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool) and x == x and abs(x) != float("inf")


def validate_envelope(msg):
    """Raise InvalidEnvelope unless msg is a dict with a safe id (and rid), string to/host/text and a numeric
    sent_epoch if present. Returns msg."""
    if not isinstance(msg, dict):
        raise InvalidEnvelope(f"envelope is {type(msg).__name__}, not an object")
    check_id(msg.get("id"), "id")
    if msg.get("rid") is not None:
        check_id(msg.get("rid"), "rid")
    for f in ("to", "host", "text"):
        if not isinstance(msg.get(f), str):
            raise InvalidEnvelope(f"field {f!r} is missing or not a string")
    if not msg["to"].strip() or not msg["host"].strip():
        raise InvalidEnvelope("field 'to' or 'host' is empty")
    if "sent_epoch" in msg and not _is_num(msg["sent_epoch"]):
        raise InvalidEnvelope("sent_epoch is not a number")
    for f in ("from", "from_sid", "from_host", "sent_at", "rerouted_from"):
        if msg.get(f) is not None and not isinstance(msg.get(f), str):
            raise InvalidEnvelope(f"field {f!r} is not a string")
    return msg


def check_key(key):
    """A store key must be a relative path of plain components: no '', '.', '..', no absolute path,
    no backslash or NUL. Returns key; raises InvalidEnvelope."""
    if not isinstance(key, str) or not key or "\x00" in key or "\\" in key or key.startswith("/"):
        raise InvalidEnvelope(f"store key {str(key)[:60]!r} is not a relative path")
    parts = key.split("/")
    if parts[-1] == "":
        parts = parts[:-1]              # a listing prefix ("relay/inbox/host/")
    if any(p in ("", ".", "..") for p in parts):
        raise InvalidEnvelope(f"store key {key[:60]!r} has an empty, '.' or '..' component")
    return key


def contained(path, root):
    """The real path of path must stay under the real path of root (second guard at each write)."""
    rp, rr = os.path.realpath(path), os.path.realpath(root)
    if rp != rr and not rp.startswith(rr.rstrip(os.sep) + os.sep):
        raise InvalidEnvelope(f"path {path[:80]!r} escapes {root[:80]!r}")
    return path


def clean_field(s, limit=120):
    """A header field for delivered text: control characters, newlines and ']' removed, so a field
    cannot end the header early or start a second header/attest line."""
    return _BAD_CHARS.sub("", "" if s is None else str(s))[:limit]
