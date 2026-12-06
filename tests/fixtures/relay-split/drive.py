"""Characterization driver for the relay split. Runs one deterministic scenario through bin/relay and
bin/relay-inbox (directory store, fake registry, fake courier, fake inbox socket) and prints a
normalised transcript: every CLI output plus every file in the store and the state dir.
Ids, times, epochs, pids and the tmp path are replaced by placeholders so two runs compare equal.
usage: drive.py <repo root>"""
import json, os, re, socket, subprocess, sys, tempfile, threading, time

ROOT = sys.argv[1]
PY = sys.executable
tmp = tempfile.mkdtemp(prefix="rsplit.")
store, sess, state, proj = (os.path.join(tmp, d) for d in ("store", "sess", "state", "proj"))
for d in (store, sess, state, proj):
    os.makedirs(d)
courier = os.path.join(tmp, "courier.sh")
with open(os.path.join(tmp, "relay-config.json"), "w") as fh:
    fh.write('{"personas": ["alpha", "beta", "gamma"], "host_aliases": {"east": "host-east", "west": "host-west"}}')
with open(courier, "w") as fh:
    fh.write('#!/usr/bin/env bash\nprintf \'%s\\n%s\\n---\\n\' "$1" "$2" >> "$COURIER_LOG"\n'
             'printf \'{"success":true,"msg_id":"cccc0000-1111","to":"%s"}\\n\' "$1"\n')
BASE = dict(os.environ, RELAY_STORE="dir:" + store, RELAY_SESSIONS_DIR=sess, RELAY_STATE_DIR=state,
            RELAY_PROJECTS_DIR=proj, RELAY_ASSUME_ALIVE="1", RELAY_DELIVER_CMD="bash " + courier,
            COURIER_LOG=os.path.join(tmp, "courier.log"), RELAY_CONFIG=os.path.join(tmp, "relay-config.json"),
            RELAY_ESCALATE_CONFIG=os.path.join(tmp, "none.json"),
            RELAY_CLAUDE_VERSION="9.9.9", PYTHONDONTWRITEBYTECODE="1", XDG_CONFIG_HOME=os.path.join(tmp, "xdg"))
for k in ("CLAUDE_CODE_SESSION_ID", "RELAY_SENDER_NAME", "CLAUDE_CODE_MESSAGING_SOCKET",
          "CLAUDE_CODE_MESSAGING_TOKEN", "CLAUDE_SESSION_ID"):
    BASE.pop(k, None)
ids, out = [], []


def _scutil_name():
    try:
        return subprocess.run(["scutil", "--get", "LocalHostName"], capture_output=True, text=True,
                              timeout=5).stdout.strip().lower()
    except Exception:
        return ""


def norm(s):
    s = s.replace(tmp, "$TMP")
    for i, m in enumerate(ids):
        s = s.replace(m, "ID%d" % (i + 1))
        s = re.sub(r"\b%s\b" % m.split("-")[-1], "SHORT%d" % (i + 1), s)
    s = re.sub(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?[+-]\d\d:?\d\d", "TS", s)
    s = re.sub(r"\d{8}T\d{6}-[0-9a-f]{6}", "IDX", s)
    s = re.sub(r"\b1\d{9}\.\d+", "EP", s)
    s = re.sub(r'("heartbeat_age_s": )\d+', r"\1N", s)
    s = re.sub(r'("pid": |pid[ =])\d+', r"\1PID", s)
    # the sender of a no-session send is "shell@<this machine>": pin it so the golden is host-independent
    # (relay asks scutil first on macOS, so on VPN the two names differ: pin both)
    for hn in {socket.gethostname().split(".")[0].lower(), _scutil_name()} - {""}:
        s = re.sub(r"\bshell@%s\b" % re.escape(hn), "shell@HOSTNAME", s)
    return s


def run(label, prog, *args, env=None, stdin=None):
    e = dict(BASE, **(env or {}))
    r = subprocess.run([PY, os.path.join(ROOT, "bin", prog)] + list(args), env=e, input=stdin,
                       capture_output=True, text=True, timeout=120)
    out.append("### %s  [exit %d]" % (label, r.returncode))
    if r.stdout:
        out.append("stdout:\n" + norm(r.stdout).rstrip("\n"))
    if r.stderr:
        out.append("stderr:\n" + norm(r.stderr).rstrip("\n"))
    for m in re.findall(r"^queued (\S+) ", r.stdout, re.M):
        if m not in ids:
            ids.append(m)
    if prog == "relay" and args and args[0] in ("send", "check"):
        time.sleep(1.1)     # ids are second-resolution + random: one id per second keeps store order stable
    return r


def reg(fname, **kw):
    with open(os.path.join(sess, fname), "w") as fh:
        fh.write(kw["raw"] if "raw" in kw else json.dumps(kw))


SA, SB, SS = "aaaa1111-2222-3333-4444-555566667777", "bbbb2222-3333-4444-5555-666677778888", "eeee5555-6666-7777-8888-999900001111"
SOCK = os.path.join(tmp, "b.sock")
reg("1.json", pid=1, sessionId=SA, name="s-a", agent="alpha", status="idle", messagingSocketPath="/nope")
reg("2.json", pid=2, sessionId=SB, name="s-b", agent="gamma", status="busy", messagingSocketPath=SOCK)
reg("3.json", raw="null")
reg("4.json", pid=4, sessionId="cccc", name="")        # no name: not addressable
reg("5.json", raw="{not json")
os.makedirs(os.path.join(state, "bridges"))
with open(os.path.join(state, "bridges", SB + ".json"), "w") as fh:
    json.dump({"pid": os.getpid(), "sid": SB, "sock": SOCK, "at": "x"}, fh)

run("poll h1 (heartbeat)", "relay", "poll", "--once", env={"RELAY_HOST": "h1"})
run("sessions", "relay", "sessions")
run("resolve name", "relay", "resolve", "s-a")
run("resolve persona json", "relay", "resolve", "--json", "gamma")
run("resolve prefix", "relay", "resolve", SA[:8])
run("resolve none json", "relay", "resolve", "--json", "zzz")
S = dict(RELAY_HOST="h2", CLAUDE_CODE_SESSION_ID=SS, RELAY_SENDER_NAME="gamma")
run("send courier", "relay", "send", "h1", "s-a", "hello", "world", env=S)
run("send urgent bridge", "relay", "send", "--urgent", "--escalate-after", "5", "h1", "s-b", "urgent msg", env=S)
run("send star", "relay", "send", "h1", "*", "to everyone", env=S)
run("send nobody", "relay", "send", "h1", "nobody", "x", env=S)
run("send alias east, no sid", "relay", "send", "east", "s-a", "alias")
run("send all", "relay", "send", "all", "s-a", "fan out", env=S)
run("send h1,h3 (h3 offline)", "relay", "send", "h1,h3", "s-a", "multi", env=S)
run("send bad usage", "relay", "send", "h1")
run("send bad escalate", "relay", "send", "--escalate-after", "x", "h1", "a", "b")
run("ls", "relay", "ls")
run("ls h1", "relay", "ls", "h1")
for n in (1, 2):
    run("poll h1 pass %d" % n, "relay", "poll", "--once", env={"RELAY_HOST": "h1"})
run("poll east (alias inbox)", "relay", "poll", "--once", env={"RELAY_HOST": "host-east"})
# bridge answers: spool -> done marker -> delivered; then a transcript read
spool = os.path.join(state, "spool", SB)
done = os.path.join(spool, "done")
for n in sorted(os.listdir(spool)):
    if n.endswith(".json"):
        os.makedirs(done, exist_ok=True)
        with open(os.path.join(done, n), "w") as fh:
            json.dump({"id": n[:-5], "ok": True, "detail": "socket write ok", "at": "t", "epoch": 1700000000.5}, fh)
os.makedirs(os.path.join(proj, "-w"))
with open(os.path.join(proj, "-w", SB + ".jsonl"), "w") as fh:
    for m in ids[1:2]:
        fh.write(json.dumps({"type": "user", "timestamp": "2026-11-04T10:00:00Z",
                             "message": {"role": "user", "content": "[relay from x, id %s]" % m}}) + "\n")
run("poll h1 (bridge done + read)", "relay", "poll", "--once", env={"RELAY_HOST": "h1"})
run("status all", "relay", "status")
for i, m in enumerate(ids):
    run("status id%d" % (i + 1), "relay", "status", m)
run("status short id", "relay", "status", ids[0].split("-")[-1])
run("status unknown", "relay", "status", "nope-0000")
run("reply", "relay", "reply", ids[0], "the answer", env={"RELAY_HOST": "h1"})
run("reply unknown", "relay", "reply", "nope-0000", "x")
run("dash", "relay", "dash", env={"RELAY_HOST": "h1"})
run("dash json", "relay", "dash", "--json", env={"RELAY_HOST": "h1"})
run("ack", "relay", "ack", ids[1].split("-")[-1])
run("ack none", "relay", "ack", "zzzz")
run("poll h1 (urgent resolved)", "relay", "poll", "--once", env={"RELAY_HOST": "h1"})
run("unknown command", "relay", "bogus")
run("help", "relay", "--help")
run("unreachable store", "relay", "ls", env={"RELAY_STORE": "dir:" + os.path.join(tmp, "nope")})
run("check (no poller: not delivered)", "relay", "check", "h9", "s-a", "--timeout", "0", "--interval", "1", env={"RELAY_HOST": "h2"})
# relay-inbox: ensure (no spawn) and run one pass against a fake inbox socket
SID2 = SB
run("inbox ensure no env", "relay-inbox", "ensure", stdin=json.dumps({"session_id": SID2}))
run("inbox ensure", "relay-inbox", "ensure", stdin=json.dumps({"session_id": "dddd"}),
    env={"CLAUDE_CODE_MESSAGING_SOCKET": SOCK, "CLAUDE_CODE_MESSAGING_TOKEN": "tok", "RELAY_INBOX_NOSPAWN": "1"})
got = []
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(SOCK)
srv.listen(1)
srv.settimeout(20)


def accept():
    c, _ = srv.accept()
    c.settimeout(2)
    buf = b""
    try:
        while True:
            b = c.recv(65536)
            if not b:
                break
            buf += b
    except Exception:
        pass
    got.append(buf.decode())


th = threading.Thread(target=accept)
th.start()
os.makedirs(spool, exist_ok=True)
with open(os.path.join(spool, "mmm.json"), "w") as fh:
    json.dump({"id": "mmm", "text": "line1\nline2"}, fh)
with open(os.path.join(spool, "bad.json"), "w") as fh:
    fh.write("{")
run("inbox run once", "relay-inbox", "run", "--sid", SB, "--sock", SOCK,
    env={"RELAY_INBOX_ONCE": "1", "CLAUDE_CODE_MESSAGING_TOKEN": "tok"})
th.join()
out.append("### inbox socket received\n" + norm("".join(got)).rstrip("\n"))
run("inbox run without args", "relay-inbox", "run")
run("inbox status", "relay-inbox", "status")
run("inbox usage", "relay-inbox")
# every file, normalised
for label, base in (("store", store), ("state", state)):
    files = []
    for dp, _, fns in os.walk(base):
        for fn in fns:
            p = os.path.join(dp, fn)
            files.append((norm(os.path.relpath(p, base)), p))
    for rel, p in sorted(files):
        if rel.endswith("poll.pid"):      # the poller's lock file: pid and start time, never stable
            continue
        if rel.endswith(("relay.log", "relay-inbox.log", "checks.log")):
            body = "\n".join(norm(re.sub(r"^\S+ \S+ ", "", l)) for l in open(p).read().splitlines())
        else:
            body = norm(open(p, encoding="utf-8", errors="replace").read())
        out.append("=== %s/%s\n%s" % (label, rel, body.rstrip("\n")))
cl = os.path.join(tmp, "courier.log")
if os.path.exists(cl):
    out.append("=== courier.log\n" + norm(open(cl).read()).rstrip("\n"))
print("\n".join(out))
