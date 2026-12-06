"""relay's optional config file. Everything here has a plain default, so relay works with no file at all.

Location: $RELAY_CONFIG if set (then the file must exist), else
${XDG_CONFIG_HOME:-~/.config}/relay/config.json (absent is fine). JSON object, every key optional:

    personas       ["name", ...]   lower-case agent names (the registry's `agent` field) that `relay send`
                                   may address as "the one live session of that agent". Default: none.
    host_aliases   {"alias": "real-host", ...}   friendly names canonicalised on send/ls; the poller also
                                   drains an alias's inbox. Default: none.
    ticks          [{"name", "cmd": [argv...], "every_s", "timeout_s", "log", "enabled_if"}, ...]
                                   child commands the poll loop runs (never in `poll --once`). One child per
                                   tick at a time; a child still running after timeout_s (default 600, 0 =
                                   never) is killed. "{python}" in cmd is this interpreter; an arg starting with ~ or $
                                   has ~ and $VAR expanded (other args are left alone).
                                   "log": true appends output to <state>/<name>-tick.log (default: discarded).
                                   "enabled_if": {"json_file": path, "key": k, "equals": v} runs the tick only
                                   while that JSON file holds that value. Env RELAY_TICK_EVERY_<NAME> overrides
                                   every_s (0 = never).
    status_files   [{"name", "path", "fields": [...]}, ...]   JSON status files written by other tools. The
                                   heartbeat carries the listed fields under <name>; `relay dash` shows them.
    stalled_busy_min   number   minutes a READ message's target session may sit "busy" with no status change before
                                   `relay status` / `relay dash` call the message STALLED (default 30). A target that
                                   is waiting on a permission prompt is STALLED at once.
    prune_days     number      the poller deletes receipts and urgent / urgent-done markers last modified more than
                                   this many days ago, at most once an hour (default 14; 0 = never prune).
    read_no_reply_min  number   minutes after a message is READ with no reply back to its sender before
                                   `relay status` / `relay dash` call it "read, no reply" (default 20).
    undeliverable_cmd  [argv...]   run as a child (message as JSON on stdin) when a message cannot be delivered or
                                   re-routed: see relay_poll.undeliverable. Absent = log only.
    deadletter_dir  "path"   where the full JSON of a message (text included) is written before it is removed at
                                   TTL or handed to undeliverable_cmd. Default <state>/deadletter; env
                                   RELAY_DEADLETTER_DIR overrides. Never emptied by relay.
    attest_cmd     [argv...]   run by `relay send` as a child (same "{python}" and ~/$VAR expansion as ticks); it
                                   prints one JSON object (see relaylib/relay_attest.py) that is stored in the
                                   envelope field "attest" and shown, as one header line, by the relay-inbox
                                   bridge only. Nothing a caller types can set it. Absent = no attest field.
    attest_prefix  "string"    the first-line prefix the bridge writes before the attest JSON (non-empty, one line,
                                   default "[relay-attest] "). The reader also strips the legacy "[sean-typed-remote] ".
    attest_key_file "path"     HMAC key (mode 600, >= 16 bytes) that signs this host's attests and verifies received ones.
                                   Keep it OUT of the bucket credentials; distribute it out of band. Without a key the
                                   receiver drops every attest (see README "Attest").
    attest_keys    {"host": "keyfile"}   per-sender-host verification keys (checked before attest_key_file).
    attest_max_age_s  number   a signed attest older than this at the receiver is dropped (default 600).
    attest_timeout_s  number   kill it after this many seconds (default 10); a failure never blocks a send.
    undeliverable_timeout_s  number   kill that child after this many seconds (default 60).
    escalation     {"who": "the operator", "rungs": [...]}   who gets paged (wording only) and, optionally, the
                                   page ladder (else <state>/escalate.json, see relay_poll.escalation_rungs).

A file that exists but is not a JSON object is an error (ConfigError), never silently ignored."""
import json
import os

_cache = {}


class ConfigError(Exception):
    pass


def path():
    p = os.environ.get("RELAY_CONFIG")
    if p:
        return os.path.expanduser(p), True
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    return os.path.join(base, "relay", "config.json"), False


def load():
    p, explicit = path()
    if p in _cache:
        return _cache[p]
    try:
        with open(p, encoding="utf-8") as fh:
            cfg = json.load(fh)
    except FileNotFoundError:
        if explicit:
            raise ConfigError(f"RELAY_CONFIG {p} does not exist")
        cfg = {}
    except (OSError, ValueError) as e:
        raise ConfigError(f"{p}: {e}")
    if not isinstance(cfg, dict):
        raise ConfigError(f"{p}: top level must be a JSON object")
    _cache[p] = cfg
    return cfg


def expand(a):
    """Path-like config strings (starting with ~ or $) get ~ and $VAR/${VAR} expanded; anything else is
    left alone, so an `sh -c` script in a tick's cmd is never rewritten."""
    a = str(a)
    return os.path.expandvars(os.path.expanduser(a)) if a[:1] in ("~", "$") else a


def _typed(key, kind, default):
    v = load().get(key, default)
    if not isinstance(v, kind):
        raise ConfigError(f"{path()[0]}: `{key}` must be a {kind.__name__}")
    return v


def personas():
    return tuple(str(x).lower() for x in _typed("personas", list, []))


def host_aliases():
    return {str(k).lower(): str(v).lower() for k, v in _typed("host_aliases", dict, {}).items()}


def ticks():
    return _typed("ticks", list, [])


def status_files():
    return _typed("status_files", list, [])


def read_no_reply_min():
    v = load().get("read_no_reply_min", 20)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v < 0:
        raise ConfigError(f"{path()[0]}: `read_no_reply_min` must be a non-negative number")
    return float(v)


def prune_days():
    """Age in days after which the poller deletes receipts and urgent markers (default 14; 0 = never)."""
    v = load().get("prune_days", 14)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v < 0:
        raise ConfigError(f"{path()[0]}: `prune_days` must be a non-negative number")
    return float(v)


def stalled_busy_min():
    v = load().get("stalled_busy_min", 30)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v < 0:
        raise ConfigError(f"{path()[0]}: `stalled_busy_min` must be a non-negative number")
    return float(v)


def undeliverable_cmd():
    """argv list run (message as JSON on stdin) when a message cannot be delivered; None when not configured."""
    v = load().get("undeliverable_cmd")
    if v is None:
        return None
    if not isinstance(v, list) or not v or not all(isinstance(a, str) for a in v):
        raise ConfigError(f"{path()[0]}: `undeliverable_cmd` must be a non-empty list of strings")
    return v


def attest_cmd():
    """argv list run by `relay send` to produce the envelope's attest; None when not configured."""
    v = load().get("attest_cmd")
    if v is None:
        return None
    if not isinstance(v, list) or not v or not all(isinstance(a, str) for a in v):
        raise ConfigError(f"{path()[0]}: `attest_cmd` must be a non-empty list of strings")
    return v


DEFAULT_ATTEST_PREFIX = "[relay-attest] "


def attest_prefix():
    """The header prefix the bridge writes before the attest JSON (a non-empty single-line string)."""
    v = load().get("attest_prefix", DEFAULT_ATTEST_PREFIX)
    if not isinstance(v, str) or not v.strip() or "\n" in v or "\r" in v:
        raise ConfigError(f"{path()[0]}: `attest_prefix` must be a non-empty single-line string")
    return v


DEFAULT_ATTEST_MAX_AGE_S = 600
MIN_KEY_BYTES = 16


def attest_max_age_s():
    """Seconds after its send-time stamp a signed attest is still accepted by the receiver (default 600)."""
    v = load().get("attest_max_age_s", DEFAULT_ATTEST_MAX_AGE_S)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
        raise ConfigError(f"{path()[0]}: `attest_max_age_s` must be a positive number")
    return float(v)


def _read_key(p, what):
    """The bytes of a key file. A key file must be a regular file, not group/world accessible (mode 600; the
    check is skipped on Windows, which has no such mode bits) and at least MIN_KEY_BYTES long."""
    import stat
    p = expand(p)
    try:
        st = os.stat(p)
    except OSError as e:
        raise ConfigError(f"{path()[0]}: {what} {p}: {e.strerror or e}")
    if not stat.S_ISREG(st.st_mode):
        raise ConfigError(f"{path()[0]}: {what} {p} is not a regular file")
    if os.name != "nt" and st.st_mode & 0o077:
        raise ConfigError(f"{path()[0]}: {what} {p} has mode {st.st_mode & 0o777:03o}; it must not be readable "
                          "by group or others (chmod 600)")
    with open(p, "rb") as fh:
        k = fh.read().strip()
    if len(k) < MIN_KEY_BYTES:
        raise ConfigError(f"{path()[0]}: {what} {p} holds fewer than {MIN_KEY_BYTES} bytes")
    return k


def _key_path(key):
    v = load().get(key)
    if v is None:
        return None
    if not isinstance(v, str) or not v.strip():
        raise ConfigError(f"{path()[0]}: `{key}` must be a path string")
    return v


def attest_keys():
    """{host: key file path} from `attest_keys` (lower-case host names); {} when absent."""
    v = load().get("attest_keys", {})
    if not isinstance(v, dict) or not all(isinstance(k, str) and isinstance(p, str) and p.strip()
                                          for k, p in v.items()):
        raise ConfigError(f"{path()[0]}: `attest_keys` must be an object of host -> key file path")
    return {k.lower(): p for k, p in v.items()}


def attest_key_for(host):
    """The key (bytes) for attests from `host`: attest_keys[host] if listed, else attest_key_file, else None.
    A key file that is missing, too open (not mode 600) or too short is a ConfigError."""
    m = attest_keys()
    p = m.get(str(host).lower())
    if p is not None:
        return _read_key(p, "attest_keys entry for " + str(host))
    p = _key_path("attest_key_file")
    return _read_key(p, "attest_key_file") if p else None


def attest_keys_check():
    """Raise ConfigError for any configured attest key file that is unusable (loud at send and in `relay check`)."""
    attest_max_age_s()
    p = _key_path("attest_key_file")
    if p:
        _read_key(p, "attest_key_file")
    for h, kp in attest_keys().items():
        _read_key(kp, "attest_keys entry for " + h)


def attest_timeout_s():
    v = load().get("attest_timeout_s", 10)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
        raise ConfigError(f"{path()[0]}: `attest_timeout_s` must be a positive number")
    return float(v)


def deadletter_dir(default):
    """Directory for dead letters: env RELAY_DEADLETTER_DIR, else config `deadletter_dir`, else `default`."""
    v = os.environ.get("RELAY_DEADLETTER_DIR") or load().get("deadletter_dir")
    if v is None:
        return default
    if not isinstance(v, str) or not v:
        raise ConfigError(f"{path()[0]}: `deadletter_dir` must be a non-empty string")
    return os.path.expanduser(os.path.expandvars(v))


def undeliverable_timeout_s():
    v = load().get("undeliverable_timeout_s", 60)
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v <= 0:
        raise ConfigError(f"{path()[0]}: `undeliverable_timeout_s` must be a positive number")
    return float(v)


def escalation():
    return _typed("escalation", dict, {})


def who():
    """Who an escalation pages, for wording only."""
    return str(escalation().get("who") or "the operator")
