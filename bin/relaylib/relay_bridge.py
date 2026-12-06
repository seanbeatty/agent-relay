"""relay_bridge -- implementation of bin/relay-inbox (the shim keeps the entry point and the spawn path).

relay-inbox -- the per-session end of relay v2. Zero model calls.

WHY
relay v1 delivered through a headless `claude -p --model haiku` call, because a poller
is a different process and cannot write into another session's inbox: that needs the
session's own messaging token. Reading ~/.claude/sessions/*.key instead is not ours to do
(a format we do not own).

A hook, though, runs INSIDE the session and has CLAUDE_CODE_MESSAGING_SOCKET and
CLAUDE_CODE_MESSAGING_TOKEN in its env. That is how a hook can post into its own session. So each session runs a tiny bridge, started from its own hook:

    relay poll (host poller)                     relay-inbox run (one per live session)
      resolves <to> -> sessionId                   watches <state>/spool/<sid>/
      writes <state>/spool/<sid>/<id>.json  -->    post()s the text into its OWN inbox
      reads <state>/spool/<sid>/done/<id>.json <-- writes done/<id>.json {ok, detail, at}
      writes the "delivered" receipt to R2         exits when its session's pid dies

USAGE
    relay-inbox ensure      from a SessionStart or Stop hook (reads the hook JSON on stdin
                            for session_id). Starts a bridge for this session if none is
                            alive. Always exits 0 and fast: a hook must never block a turn.
    relay-inbox run --sid <id> --sock <path>     the bridge loop (started by ensure)
    relay-inbox status      bridges on this host and whether each is alive

ENV
    RELAY_STATE_DIR      default ~/.claude/relay
    RELAY_SESSIONS_DIR   default $CLAUDE_CONFIG_DIR/sessions, else ~/.claude/sessions
    RELAY_INBOX_ONCE=1   run: one pass then exit (tests)
    RELAY_ASSUME_ALIVE=1 skip pid checks (tests)
    RELAY_INBOX_NOSPAWN=1  ensure: print the command instead of starting it (tests)

Registering the hook is a settings.json change, which is the operator's to make.
"""
import json
import os
import subprocess
import sys
import time

from relaylib import relay_attest, session_inbox as si
from relaylib.clock import now_iso_local_offset as now_iso

STATE = os.path.expanduser(os.environ.get("RELAY_STATE_DIR", "~/.claude/relay"))
SESS = os.environ.get("RELAY_SESSIONS_DIR")
ALIVE = os.environ.get("RELAY_ASSUME_ALIVE") == "1"
POLL = 2
BEAT = 30
GRACE = 120   # seconds a bridge waits for its session to appear in the registry


def log(msg):
    try:
        os.makedirs(STATE, exist_ok=True)
        with open(os.path.join(STATE, "relay-inbox.log"), "a", encoding="utf-8") as fh:
            fh.write("%s pid=%d %s\n" % (now_iso(), os.getpid(), msg))
    except Exception:
        pass


def bridge_file(sid):
    return os.path.join(STATE, "bridges", sid + ".json")


def read_json(p):
    try:
        with open(p, encoding="utf-8") as fh:
            return json.load(fh)
    except Exception:
        return None


def write_json(p, obj):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    tmp = p + ".tmp%d" % os.getpid()
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(obj, fh)
    os.replace(tmp, p)


def bridge_alive(sid, sock=None):
    b = read_json(bridge_file(sid))
    if not b:
        return False
    if sock and b.get("sock") != sock:
        return False
    return ALIVE or si.pid_alive(b.get("pid"))


def owner_state(sid, sock):
    """'alive' | 'gone' | 'unknown' for the session this bridge serves."""
    for r in si.registry(SESS, assume_alive=True):   # non-dict registry files are skipped by registry()
        if r.get("sessionId") == sid:
            if r.get("messagingSocketPath") and sock and r["messagingSocketPath"] != sock:
                return "gone"      # the socket now belongs to a newer process
            return "alive" if (ALIVE or si.pid_alive(r.get("pid"))) else "gone"
    return "unknown"


def cmd_ensure(_args, script):
    try:
        raw = sys.stdin.read() if not sys.stdin.isatty() else ""
        hook = json.loads(raw) if raw.strip() else {}
    except Exception:
        hook = {}
    sid = hook.get("session_id") or os.environ.get("CLAUDE_SESSION_ID") or ""
    sock = os.environ.get("CLAUDE_CODE_MESSAGING_SOCKET") or ""
    if not sid or not sock or not os.environ.get("CLAUDE_CODE_MESSAGING_TOKEN"):
        log("ensure: no session id / socket / token in hook env; bridge not started")
        return 0
    if bridge_alive(sid, sock):
        return 0
    cmd = [sys.executable, script, "run", "--sid", sid, "--sock", sock]
    if os.environ.get("RELAY_INBOX_NOSPAWN") == "1":
        print("would start: " + " ".join(cmd[2:]))
        return 0
    try:
        kw = {"stdin": subprocess.DEVNULL, "stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL,
              "close_fds": True}
        if sys.platform == "win32":
            kw["creationflags"] = 0x00000008 | 0x00000200 | 0x08000000  # DETACHED | NEW_GROUP | NO_WINDOW
        else:
            kw["start_new_session"] = True
        p = subprocess.Popen(cmd, env=os.environ.copy(), **kw)
        log("ensure: started bridge pid=%d sid=%s" % (p.pid, sid[:8]))
    except Exception as e:
        log("ensure: could not start bridge: %s" % e)
    return 0


def one_pass(sid, sock, token):
    spool = os.path.join(STATE, "spool", sid)
    done = os.path.join(spool, "done")
    try:
        names = sorted(n for n in os.listdir(spool) if n.endswith(".json"))
    except FileNotFoundError:
        return 0
    n = 0
    for name in names:
        p = os.path.join(spool, name)
        msg = read_json(p)
        if not msg or "id" not in msg or "text" not in msg:
            write_json(os.path.join(done, name), {"ok": False, "detail": "unparseable spool file", "at": now_iso()})
            os.remove(p)
            continue
        # the attest header goes in front of the relay header, on this path only (see relay_attest). It is shown
        # only when the poller verified the signature (sig_ok) AND it still verifies here against this host's key.
        att, sig_ok = msg.get("attest"), False
        if isinstance(att, dict) and msg.get("sig_ok") is True:
            sig_ok, why = relay_attest.verify_sig(att, msg["id"], msg.get("to", ""), msg.get("host", ""))
            if not sig_ok:
                log("%s attest dropped at the bridge: %s" % (msg["id"], why))
        ok, detail = si.post(sock, token, relay_attest.header(att if sig_ok else None, sig_ok, msg.get("signer", ""))
                             + msg["text"])
        rec = {"id": msg["id"], "ok": ok, "detail": detail, "at": now_iso(), "epoch": time.time()}
        if "sig_ok" in msg or isinstance(att, dict):
            rec["sig_ok"] = sig_ok
        if sig_ok:
            # the receiving host's own record of what was posted: the poller keeps this done file (it is the
            # only copy once the spool file is removed), so a verifier can compare it with what arrived.
            # Only a verified attest is recorded; sig_ok is True there and the signer is the key-holder's host.
            rec["attest"], rec["text"], rec["signer"] = att, msg["text"], msg.get("signer", "")
        write_json(os.path.join(done, name), rec)
        os.remove(p)     # no blind retry: a write that half-worked could double-deliver
        log("%s %s %s" % (msg["id"], "posted" if ok else "FAILED", detail))
        n += ok
    return n


def cmd_run(args):
    def opt(k):
        return args[args.index(k) + 1] if k in args else ""
    sid, sock = opt("--sid"), opt("--sock")
    token = os.environ.get("CLAUDE_CODE_MESSAGING_TOKEN") or ""
    if not sid or not sock:
        print("relay-inbox run: --sid and --sock are required", file=sys.stderr)
        return 2
    if bridge_alive(sid) and read_json(bridge_file(sid)).get("pid") != os.getpid() and not ALIVE:
        return 0       # another bridge won the race
    started, last_beat, last_owner = time.time(), 0, time.time()
    log("run: bridge for sid=%s sock=%s" % (sid[:8], sock))
    while True:
        if time.time() - last_beat >= BEAT:
            write_json(bridge_file(sid), {"pid": os.getpid(), "sid": sid, "sock": sock,
                                          "at": now_iso(), "epoch": time.time()})
            last_beat = time.time()
        try:
            one_pass(sid, sock, token)
        except Exception as e:
            log("pass error: %s %s" % (type(e).__name__, e))
        if os.environ.get("RELAY_INBOX_ONCE") == "1":
            return 0
        if time.time() - last_owner >= BEAT:
            st = owner_state(sid, sock)
            last_owner = time.time()
            if st == "gone" or (st == "unknown" and time.time() - started > GRACE):
                log("run: session %s is %s; bridge exits" % (sid[:8], st))
                try:
                    os.remove(bridge_file(sid))
                except Exception:
                    pass
                return 0
        time.sleep(POLL)


def cmd_status(_args):
    d = os.path.join(STATE, "bridges")
    try:
        names = sorted(os.listdir(d))
    except FileNotFoundError:
        names = []
    if not names:
        print("(no bridges on this host)")
    for n in names:
        b = read_json(os.path.join(d, n)) or {}
        alive = ALIVE or si.pid_alive(b.get("pid"))
        print("%s  pid %s  %s  beat %s" % (n[:-5][:8], b.get("pid"), "alive" if alive else "DEAD", b.get("at")))
    return 0


def main(argv, script, usage):
    """argv: args after the program name; script: path of the bin/relay-inbox entry (ensure re-execs it);
    usage: the USAGE text printed on a bad command."""
    cmds = {"ensure": lambda a: cmd_ensure(a, script), "run": cmd_run, "status": cmd_status}
    if not argv or argv[0] not in cmds:
        print(usage)
        return 2
    return cmds[argv[0]](argv[1:]) or 0
