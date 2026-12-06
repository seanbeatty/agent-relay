"""The live-session registry: ~/.claude/sessions/<pid>.json, written by Claude Code itself.
One reader for relay and relay-inbox. Stdlib only, no work at import time.

This module lists and parses the files. It does NOT decide liveness: relay uses its own pid probes (session_inbox.pid_alive)."""
import json
import os


def claude_root():
    d = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    if d:
        return os.path.expanduser(d)
    return os.path.join(os.path.expanduser("~"), ".claude")


def sessions_dir():
    """CLAUDE_SESSIONS_DIR, else <CLAUDE_CONFIG_DIR or ~/.claude>/sessions."""
    d = os.environ.get("CLAUDE_SESSIONS_DIR", "").strip()
    if d:
        return os.path.expanduser(d)
    return os.path.join(claude_root(), "sessions")


def registry_dir():
    """RELAY_SESSIONS_DIR (relay's own override), else sessions_dir() (CLAUDE_SESSIONS_DIR, else
    <CLAUDE_CONFIG_DIR or ~/.claude>/sessions)."""
    d = os.environ.get("RELAY_SESSIONS_DIR", "").strip()
    return os.path.expanduser(d) if d else sessions_dir()


def projects_dir():
    """RELAY_PROJECTS_DIR, else <CLAUDE_CONFIG_DIR or ~/.claude>/projects."""
    d = os.environ.get("RELAY_PROJECTS_DIR", "").strip()
    return os.path.expanduser(d) if d else os.path.join(claude_root(), "projects")


def read_record(path):
    """The parsed JSON in one registry file as-is, or None if it cannot be read or parsed.
    NOT checked to be a dict: callers that need one test `isinstance(r, dict)` (relay, relay-inbox and
    session_inbox.registry skip anything else, e.g. `null` or `[1,2]`)."""
    try:
        with open(path, "r", encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return None


def list_records(d, sort=False):
    """[(path, record-or-None)] for every *.json in directory `d`. Raises OSError if `d` cannot be
    listed: that is a reportable state, not an empty registry. `sort` orders by
    file name; otherwise directory order."""
    names = [n for n in os.listdir(d) if n.endswith(".json")]
    if sort:
        names.sort()
    return [(os.path.join(d, n), read_record(os.path.join(d, n))) for n in names]
