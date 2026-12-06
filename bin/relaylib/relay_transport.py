"""relay transport: the message stores (R2 through fileshare, or a local directory), host naming
and aliases, and the local state dir. No delivery logic here. Stdlib only, no work at import time
beyond reading env.

The wire format (object keys, JSON bodies) is what the other machine's poller reads; host aliases come
from the config file (relaylib.config), none by default."""
import calendar
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from relaylib import fsx
from relaylib import config
from relaylib import validate

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))      # bin/


def fileshare_path():
    """bin/fileshare next to bin/relay, or $RELAY_FILESHARE. Resolved at call time, not import; a missing
    file raises Unreachable: never a silent fallback."""
    p = os.environ.get("RELAY_FILESHARE") or os.path.join(HERE, "fileshare")
    if not os.path.isfile(p):
        raise Unreachable(f"fileshare not found at {p} (set RELAY_FILESHARE)")
    return p


STATE_DIR = os.path.expanduser(os.environ.get("RELAY_STATE_DIR", "~/.claude/relay"))
HEARTBEAT_STALE = 600
ESCALATE_AFTER_MIN = float(os.environ.get("RELAY_ESCALATE_AFTER_MIN", 15))
# Friendly host names -> the name each poller actually reads (host_name() there), from the config's
# host_aliases. send/ls canonicalise; poll also drains its aliases' inboxes so anything already
# queued under an alias still delivers.
NOWIN = 0x08000000 if sys.platform == "win32" else 0  # CREATE_NO_WINDOW under pythonw


class Unreachable(Exception):
    """The store could not be reached. Never to be read as 'empty'."""


def host_name():
    """Stable machine name. On macOS gethostname() follows the network: on VPN it returned
    'host91-120' once, and a poller started then would read relay/inbox/host91-120/ while every
    message sent to the real name waits elsewhere. Ask scutil first."""
    if os.environ.get("RELAY_HOST"):
        return os.environ["RELAY_HOST"].split(".")[0].lower()
    if sys.platform == "darwin":
        try:
            n = subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True,
                               timeout=5).stdout.strip()
            if n:
                return n.lower()
        except Exception:
            pass
    return socket.gethostname().split(".")[0].lower()


def canon_host(h):
    h = h.lower()
    return config.host_aliases().get(h, h)


def inbox_keys(st, host):
    keys = st.ls(f"relay/inbox/{host}/")
    for alias, real in config.host_aliases().items():
        if real == host and alias != host:
            keys += st.ls(f"relay/inbox/{alias}/")
    return keys


def age_min(epoch, now=None):
    """Whole minutes since epoch, never negative. The epoch may come from the other host's
    clock (receipts are written by the receiving poller), so a few seconds of skew must not
    render as '-1m'."""
    return max(0, int(((now or time.time()) - float(epoch)) // 60))


def log(msg):
    try:
        os.makedirs(STATE_DIR, exist_ok=True)
        path = os.path.join(STATE_DIR, "relay.log")
        try:       # size-based rotation: relay.log -> relay.log.1 (one generation kept), so the log cannot grow forever
            if os.path.getsize(path) > int(os.environ.get("RELAY_LOG_MAX_BYTES", 1048576)):
                os.replace(path, path + ".1")
        except (OSError, ValueError):
            pass
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"{time.strftime('%Y-%m-%d %H:%M:%S')} {msg}\n")
    except Exception:
        pass

class DirStore:
    """Local directory backend. Tests use it; it is also a fallback for two
    sessions on one machine with no R2."""

    def __init__(self, root):
        self.root = root
        if not os.path.isdir(root):
            raise Unreachable(f"store dir {root} does not exist")

    def _p(self, key):
        validate.check_key(key)                       # no '..' components: a key never leaves the store root
        return validate.contained(os.path.join(self.root, *key.split("/")), self.root)

    def put(self, key, data):
        p = self._p(key)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        tmp = p + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            fh.write(data)
        os.replace(tmp, p)

    def get(self, key):
        try:
            with open(self._p(key), encoding="utf-8") as fh:
                return fh.read()
        except FileNotFoundError:
            return None

    def ls_meta(self, prefix):
        return [(k, os.path.getmtime(self._p(k))) for k in self.ls(prefix)]

    def rm(self, key):
        try:
            os.remove(self._p(key))
        except FileNotFoundError:
            pass

    def ls(self, prefix):
        out = []
        for dp, _, fns in os.walk(self.root):
            for fn in fns:
                if fn.endswith(".tmp"):
                    continue
                k = os.path.relpath(os.path.join(dp, fn), self.root).replace(os.sep, "/")
                if k.startswith(prefix):
                    out.append(k)
        return sorted(out)


def find_exe(name, extra):
    """shutil.which, then known install spots. A scheduler-launched pythonw on
    Windows starts with a thin PATH that lacks Git's bash and ~/.local/bin."""
    w = shutil.which(name)
    if w:
        return w
    for c in extra:
        c = os.path.expanduser(c)
        if os.path.isfile(c):
            return c
    return None


def bash_exe():
    """Git bash on Windows, never System32/bash.exe: that is WSL,
    which a scheduler-launched pythonw finds first on its PATH, and it mangles
    the Windows path to bin/fileshare (every heartbeat
    put failed with 'C:Users...fileshare: No such file')."""
    if sys.platform != "win32":
        return shutil.which("bash") or "/bin/bash"
    cands = []
    g = shutil.which("git")
    if g:
        root = os.path.dirname(os.path.dirname(g))
        cands += [os.path.join(root, "bin", "bash.exe"), os.path.join(root, "usr", "bin", "bash.exe")]
    cands += [os.path.expanduser("~/AppData/Local/Programs/Git/bin/bash.exe"),
              "C:/Program Files/Git/bin/bash.exe"]
    w = shutil.which("bash")
    if w:
        cands.append(w)
    for c in cands:
        lc = c.replace("\\", "/").lower()
        if os.path.isfile(c) and "/system32/" not in lc and "/windowsapps/" not in lc:
            return c
    return "bash"


FS_NOT_FOUND = 5      # fileshare exit code: the object does not exist (HTTP 404), see bin/fileshare --help


class R2Store:
    """R2 through bin/fileshare, so signing, status checks and the
    empty-vs-unreachable rule live in one place."""

    def _run(self, *args):
        bash = bash_exe()
        fs = fileshare_path()
        try:
            r = subprocess.run([bash, fs, *args], capture_output=True, text=True, encoding="utf-8", errors="replace",
                               timeout=120, creationflags=NOWIN,
                               env=os.environ)   # FILESHARE_ENV, if set, names the credentials file
        except Exception as e:
            raise Unreachable(f"fileshare {args[0]} did not run: {e}")
        if r.returncode == 3 or "cannot reach R2" in r.stderr or "no HTTP status" in r.stderr:
            raise Unreachable(f"fileshare {args[0]}: {r.stderr.strip()[:200]}")
        return r

    def put(self, key, data):
        validate.check_key(key)
        fd, tmp = tempfile.mkstemp(suffix=".json")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(data)
            self._listings = None
            r = self._run("put", tmp, key)
            if r.returncode != 0:
                raise RuntimeError(f"put {key}: {r.stderr.strip()[:200]}")
        finally:
            try:
                os.remove(tmp)
            except Exception:
                pass

    def get(self, key):
        validate.check_key(key)
        fd, tmp = tempfile.mkstemp(suffix=".json")
        os.close(fd)
        try:
            r = self._run("get", key, tmp)
            if r.returncode != 0:
                if r.returncode == FS_NOT_FOUND:     # fileshare's exit 5, decided from the HTTP status
                    return None
                raise RuntimeError(f"get {key}: {r.stderr.strip()[:200]}")
            with open(tmp, encoding="utf-8") as fh:
                return fh.read()
        finally:
            try:
                os.remove(tmp)
            except Exception:
                pass

    def rm(self, key):
        validate.check_key(key)
        self._listings = None
        r = self._run("rm", key)
        if r.returncode not in (0, FS_NOT_FOUND):
            raise RuntimeError(f"rm {key}: {r.stderr.strip()[:200]}")

    _listings = None     # {prefix: (listed_at, [keys])}

    def ls(self, prefix):
        # A v3 pass asks for 3-5 prefixes and repeats them, so reuse a listing for a few seconds. Each
        # call asks the bucket for ITS prefix only (fileshare follows every continuation page). Any
        # put/rm by this process invalidates the cache.
        if self._listings is None:
            self._listings = {}
        hit = self._listings.get(prefix)
        if hit is None or time.time() - hit[0] > 5:
            r = self._run("ls", prefix) if prefix else self._run("ls")
            if r.returncode != 0:
                raise RuntimeError(f"ls: {r.stderr.strip()[:200]}")
            keys = [] if r.stdout.startswith("(bucket") else r.stdout.splitlines()
            hit = self._listings[prefix] = (time.time(), keys)
        return sorted(k for k in hit[1] if k.startswith(prefix))

    def ls_meta(self, prefix):
        """[(key, last_modified_epoch)] under prefix, for age-based pruning (never cached)."""
        r = self._run("ls", "--long", prefix) if prefix else self._run("ls", "--long")
        if r.returncode != 0:
            raise RuntimeError(f"ls: {r.stderr.strip()[:200]}")
        out = []
        for line in ([] if r.stdout.startswith("(bucket") else r.stdout.splitlines()):
            k, _, ts = line.partition("\t")
            try:
                out.append((k, calendar.timegm(time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S"))))
            except ValueError:
                continue                       # no usable timestamp: never prune it
        return sorted(out)


def store():
    s = os.environ.get("RELAY_STORE", "")
    if s.startswith("dir:"):
        return DirStore(s[4:])
    return R2Store()


def state_path(name):
    return os.path.join(STATE_DIR, name)


def state_json(name, default):
    """The JSON in <state>/<name>, or `default` if missing or unreadable."""
    return fsx.read_json(state_path(name), default)


def save_state_json(name, obj):
    fsx.atomic_write(state_path(name), json.dumps(obj))
