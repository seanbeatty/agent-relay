"""session_inbox -- (bin/relaylib) deterministic access to a live Claude Code session's inbox and transcript.

Shared by bin/relay and bin/relay-inbox.

    post(sock_path, token, text)      two JSON lines (auth, then user) into an inbox.
                                      AF_UNIX on Mac/Linux, named pipe on Windows
                                      (verified live on Windows).
                                      The token is the session's OWN
                                      CLAUDE_CODE_MESSAGING_TOKEN: only a process
                                      started from inside that session has it. Nothing
                                      here reads ~/.claude/sessions/*.key (a format we
                                      do not own).
    pid_alive(pid)                    read-only on Windows (never os.kill there).
    registry(sessions_dir)            live session records, newest per name.
    transcript_for(session_id, projects_dir)
    find_marker(path, marker, offset) scan a transcript from `offset` for a delivered
                                      message (user turn or mid-turn queued_command
                                      attachment) whose relay header carries `marker`.

No model calls, no network.
"""
import glob
import json
import os
import re
import socket
import sys

from relaylib import config, sessions


def is_named_pipe(path):
    return bool(path) and (path.startswith("\\\\.\\pipe\\") or path.startswith("\\\\?\\pipe\\"))


def post(sock_path, token, text, timeout=5):
    """Returns (ok, detail). ok only on a clean write of both lines."""
    lines = []
    if token:
        lines.append(json.dumps({"type": "auth", "token": token}) + "\n")
    lines.append(json.dumps({"type": "user", "message": {"role": "user", "content": text}}) + "\n")
    data = "".join(lines).encode("utf-8")
    if is_named_pipe(sock_path):
        try:
            with open(sock_path, "wb", buffering=0) as fh:
                fh.write(data)
            return True, "pipe write ok"
        except Exception as e:
            return False, "%s %s" % (type(e).__name__, e)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout)
        s.connect(sock_path)
        s.sendall(data)
        return True, "socket write ok"
    except Exception as e:
        return False, "%s %s" % (type(e).__name__, e)
    finally:
        try:
            s.close()
        except Exception:
            pass


def pid_alive(pid):
    """True if pid is a live process. Windows: OpenProcess + GetExitCodeProcess, never
    os.kill (any signal there, including 0, means TerminateProcess))."""
    try:
        pid = int(pid)
    except Exception:
        return False
    if pid <= 0:
        return False
    if sys.platform == "win32":
        try:
            import ctypes
            from ctypes import wintypes
            k = ctypes.windll.kernel32
            h = k.OpenProcess(0x1000, False, pid)
            if not h:
                return False
            try:
                code = wintypes.DWORD()
                if not k.GetExitCodeProcess(h, ctypes.byref(code)):
                    return False
                return code.value == 259
            finally:
                k.CloseHandle(h)
        except Exception:
            return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except Exception:
        return False


def registry(sessions_dir=None, assume_alive=False):
    """Live session records from ~/.claude/sessions/<pid>.json (the native registry, read by
    relaylib.sessions). A file that is not a JSON object is skipped."""
    d = os.path.expanduser(sessions_dir) if sessions_dir else sessions.registry_dir()
    try:
        records = sessions.list_records(d)
    except OSError:
        return []
    return [r for _, r in records
            if isinstance(r, dict) and r.get("sessionId") and (assume_alive or pid_alive(r.get("pid")))]


def transcript_for(session_id, projects_dir=None):
    """The main transcript of a session: <projects>/<cwd-slug>/<sessionId>.jsonl. Found by id
    (glob), not by re-deriving the slug, so a slug rule change cannot break it."""
    d = os.path.expanduser(projects_dir) if projects_dir else sessions.projects_dir()
    hits = glob.glob(os.path.join(glob.escape(d), "*", glob.escape(session_id) + ".jsonl"))
    if not hits:
        return None
    return max(hits, key=lambda p: os.path.getmtime(p))


_PEER_PREFIX = "Another Claude session"
# Newer Claude Code wraps a peer message: line 1 is <cross-session-message from=... ...>, the relay header is line 2.
_WRAPPER = re.compile(r"^<cross-session-message(\s[^>]*)?>$")


def _texts(e):
    """The delivered-message text of one transcript entry, as a list of strings, or [] when the entry is not
    a place a delivered message lives. Only two shapes count: a top-level user turn (its own text, never a
    tool_result block, which is command output that may merely quote an id) and a queued_command attachment
    (a message absorbed while the session was mid-turn)."""
    t = e.get("type")
    out = []
    if t == "user":
        c = (e.get("message") or {}).get("content") if isinstance(e.get("message"), dict) else e.get("message")
        if isinstance(c, str):
            out.append(c)
        elif isinstance(c, list):
            out += [b.get("text") for b in c if isinstance(b, dict) and b.get("type") == "text"
                    and isinstance(b.get("text"), str)]
        body = (e.get("origin") or {}).get("body") if isinstance(e.get("origin"), dict) else None
        if isinstance(body, str):
            out.append(body)
    elif t == "attachment":
        a = e.get("attachment")
        if isinstance(a, dict) and a.get("type") == "queued_command":
            p = a.get("prompt")
            if isinstance(p, str):
                out.append(p)
            elif isinstance(p, list):
                out += [b.get("text") for b in p if isinstance(b, dict) and isinstance(b.get("text"), str)]
    return out


def _attest_prefixes():
    """Attest header prefixes to skip: the configured one, the default, and the LEGACY "[sean-typed-remote] "
    (kept so messages queued before the rename still match their read receipt). A bad config falls back to the
    default here; the loud error is raised on send and by the bridge."""
    try:
        cur = config.attest_prefix()
    except config.ConfigError:
        cur = config.DEFAULT_ATTEST_PREFIX
    return tuple({cur, config.DEFAULT_ATTEST_PREFIX, "[sean-typed-remote] "})   # legacy


# The id lives in ONE position: the tail of the header relay_poll.relay_text writes,
#   [relay from <from> via R2, sent <at>, id <ID>(, reply-to <host>/<sid8>)?]
# The sender-controlled fields before it cannot end with a bare ", id <X>" tail because every field has
# "]" and control characters removed and the reply-to host/sid forms are token-shaped, so the match is anchored at the end of
# the line and a "id <X>" anywhere earlier in the line (inside `from`, say) is not a hit.
_HEADER_ID = re.compile(r", id ([A-Za-z0-9][A-Za-z0-9T.~_-]{0,127})(?:, reply-to [A-Za-z0-9_.:-]+/[^\s,\]/]{1,8})?\]$")


def _is_header(text, marker):
    """True if the relay header line (the first line, after Claude Code's own "Another Claude session sent a
    message:" line, or after exactly one leading <cross-session-message ...> wrapper line, which must match
    the whole line; the closing tag is never looked at) carries `id <marker>`. The header is what relay_poll.relay_text writes first, so a
    message that merely quotes the id further down, or a log tail, does not match."""
    lines = text.lstrip().split("\n")
    skip = _attest_prefixes()
    while lines and (lines[0].startswith(_PEER_PREFIX) or lines[0].startswith(skip)):
        lines.pop(0)       # Claude Code's own line, and the bridge's attest line (relay_attest.header)
    if lines and _WRAPPER.match(lines[0].rstrip()):
        lines.pop(0)       # the peer-message wrapper tag, only ahead of the header
        while lines and (lines[0].startswith(_PEER_PREFIX) or lines[0].startswith("[sean-typed-remote] ")):
            lines.pop(0)
    if not lines or not lines[0].startswith("[relay from"):
        return False
    m = _HEADER_ID.search(lines[0].rstrip())
    return m is not None and m.group(1) == marker


def find_marker(path, marker, offset=0):
    """Scan `path` from byte `offset`. Returns (timestamp_or_None, new_offset).
    A hit is a top-level (not sidechain) message entry of the session: a "user" turn, or a "queued_command"
    attachment (a message absorbed mid-turn), whose own text starts with the relay header carrying
    `id <marker>`. The id inside a tool_result, an assistant entry, a queue-operation or any later line of a
    message is NOT a hit. Only whole lines are consumed, so a line being written right now is read on the
    next pass."""
    try:
        size = os.path.getsize(path)
    except OSError:
        return None, offset
    if size < offset:          # rewritten or truncated: start again
        offset = 0
    with open(path, "rb") as fh:
        fh.seek(offset)
        chunk = fh.read()
    end = chunk.rfind(b"\n")
    if end < 0:
        return None, offset
    body, new_offset = chunk[:end + 1], offset + end + 1
    needle = marker.encode("utf-8")
    if needle not in body:
        return None, new_offset
    for raw in body.splitlines():
        if needle not in raw:
            continue
        try:
            e = json.loads(raw)
        except Exception:
            continue
        if not isinstance(e, dict) or e.get("isSidechain"):
            continue
        if any(_is_header(t, marker) for t in _texts(e)):
            return e.get("timestamp") or "unknown-time", new_offset
    return None, new_offset
