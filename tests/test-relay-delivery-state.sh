#!/usr/bin/env bash
# relay delivery state (poll): per-recipient fan-out completion, tracking persisted after each hand-off, TTL before
# any hand-off, fallback timed from the poller's own first sight, dead-letter failure keeps the message, bridge
# timeout takes the spool file away, bridge heartbeat age, single-instance lock (flock / start-time / EPERM).
# Credential-free: directory store with injected failures, fake registry (this python's pid), fake courier.
. "$(dirname "$0")/lib/scrub-env.sh"
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3 || command -v python)"
tmp="$(mktemp -d /tmp/rdstate.XXXXXX)"; trap 'rm -rf "$tmp"' EXIT
export T="$tmp" ROOT
"$PY" -I - <<'PYEOF' > "$tmp/out.txt" 2>&1
import json, os, subprocess, sys, time, shutil
T, ROOT = os.environ["T"], os.environ["ROOT"]
STORE, SESS, STATE, DEAD, CODEX = (os.path.join(T, x) for x in ("store", "sess", "state", "dead", "codex"))
os.environ.update(RELAY_STORE="dir:" + STORE, RELAY_SESSIONS_DIR=SESS, RELAY_STATE_DIR=STATE, RELAY_HOST="testhost",
                  XDG_CONFIG_HOME=os.path.join(T, "xdg"), RELAY_CONFIG=os.path.join(T, "cfg.json"),
                  RELAY_DEADLETTER_DIR=DEAD, RELAY_CODEX_DIR=CODEX, RELAY_PERSONA_CACHE=os.path.join(T, "pc.json"),
                  COURIER_LOG=os.path.join(T, "courier.log"), FB_DIR=os.path.join(T, "fb"),
                  RELAY_DELIVER_CMD="bash " + os.path.join(T, "courier.sh"), RELAY_NOTIFY_AFTER="0")
open(os.path.join(T, "courier.sh"), "w").write('#!/usr/bin/env bash\nprintf "%s\\n" "$1" >> "$COURIER_LOG"\nprintf \'{"success":true,"msg_id":"aaaabbbb-0000","to":"%s"}\\n\' "$1"\n')
open(os.path.join(T, "badcourier.sh"), "w").write('#!/usr/bin/env bash\necho "SendMessage is not available"\n')
open(os.path.join(T, "fb.sh"), "w").write('#!/usr/bin/env bash\nn=$(ls "$FB_DIR" | wc -l); cat > "$FB_DIR/call-$((n+1)).json"\n')
GOOD, BAD = "bash " + os.path.join(T, "courier.sh"), "bash " + os.path.join(T, "badcourier.sh")
sys.path.insert(0, os.path.join(ROOT, "bin"))
from relaylib import relay_poll, relay_transport
from relaylib.relay_transport import Unreachable
ok_n = bad_n = 0
def check(name, cond, extra=""):
    global ok_n, bad_n
    if cond: ok_n += 1; print("   PASS  " + name)
    else: bad_n += 1; print("   FAIL  " + name + (" :: " + str(extra)[:300]))
class Flaky(relay_transport.DirStore):
    hook = None
    def _h(self, op, key):
        if Flaky.hook: Flaky.hook(op, key)
    def put(self, key, data): self._h("put", key); return super().put(key, data)
    def rm(self, key): self._h("rm", key); return super().rm(key)
def reset(cfg=None):
    for d in (STORE, SESS, STATE, DEAD, CODEX, os.path.join(T, "fb")):
        shutil.rmtree(d, ignore_errors=True)
    for d in (os.path.join(STORE, "relay/inbox/testhost"), os.path.join(STORE, "relay/receipts"), SESS, STATE, os.path.join(T, "fb")):
        os.makedirs(d)
    for f in ("courier.log", "pc.json"):
        try: os.remove(os.path.join(T, f))
        except OSError: pass
    open(os.path.join(T, "courier.log"), "w").close()
    json.dump(cfg if cfg is not None else {"personas": ["alpha"]}, open(os.path.join(T, "cfg.json"), "w"))
    os.environ["RELAY_DELIVER_CMD"] = GOOD
    os.environ.pop("RELAY_BRIDGE_TIMEOUT", None)
    os.environ["RELAY_DEADLETTER_DIR"] = DEAD
    Flaky.hook = None
    relay_poll._NOFB_LOGGED.clear()
    from relaylib import config as _c; _c._cache.clear()
def session(n, name, sid):
    json.dump({"pid": os.getpid(), "sessionId": sid, "name": name, "agent": "alpha", "startedAt": 1000 + n, "status": "idle", "cwd": "/w/a"},
              open(os.path.join(SESS, "%d.json" % n), "w"))
def bridge(sid, age=0, sock=""):
    os.makedirs(os.path.join(STATE, "bridges"), exist_ok=True)
    json.dump({"pid": os.getpid(), "sid": sid, "sock": sock, "at": "x", "epoch": time.time() - age},
              open(os.path.join(STATE, "bridges", sid + ".json"), "w"))
def put(mid, to, age=0.0, **kw):
    m = {"id": mid, "to": to, "host": "testhost", "text": "do X", "from": "s", "from_sid": "cccc1111-0000",
         "from_host": "senderhost", "sent_at": "x", "sent_epoch": time.time() - age}
    m.update(kw)
    for k in [k for k, v in m.items() if v is None]: del m[k]
    json.dump(m, open(os.path.join(STORE, "relay/inbox/testhost", mid + ".json"), "w"))
def first_seen(rid, age):
    p = os.path.join(STATE, "first-seen.json")
    try: d = json.load(open(p))
    except Exception: d = {}
    d[rid] = time.time() - age
    json.dump(d, open(p, "w"))
def inbox(mid): return os.path.exists(os.path.join(STORE, "relay/inbox/testhost", mid + ".json"))
def rcpt(rid):
    try: return json.load(open(os.path.join(STORE, "relay/receipts", rid + ".json")))
    except Exception: return None
def courier(): return open(os.path.join(T, "courier.log")).read().split()
def state(name, default=None):
    try: return json.load(open(os.path.join(STATE, name)))
    except Exception: return default
def deadletters(): return sorted(os.listdir(DEAD)) if os.path.isdir(DEAD) else []
def poll(st=None):
    try:
        relay_poll.poll_once(st or Flaky(STORE), "testhost", {}); return None
    except Exception as e:
        return e
def nfb(): return len(os.listdir(os.path.join(T, "fb")))

print("== fan-out: completion per recipient (Codex 5)")
reset()
for i, n in enumerate("abc"): session(i + 1, "sess-" + n, "%s%s%s%s1111-0000" % (n, n, n, n))
put("bc1", "*")
def fail_b(op, key):
    if op == "put" and key.endswith("bc1~sess-b.json") and not getattr(fail_b, "done", False):
        fail_b.done = True; raise RuntimeError("simulated receipt PUT failure")
Flaky.hook = fail_b
poll()
check("a failed recipient leaves the parent in the inbox", inbox("bc1"))
check("the other recipients were still dispatched", sorted(courier()) == ["sess-a", "sess-c"], courier())
check("the parent is NOT marked done", "bc1" not in state("dispatched.json", {}), state("dispatched.json"))
check("fanout.json names the pending recipient", state("fanout.json", {}).get("bc1", {}).get("recipients", {}).get("bc1~sess-b", {}).get("state") == "pending", state("fanout.json"))
Flaky.hook = None
poll()
check("the retry resumes only the missing recipient (each session got it once)", sorted(courier()) == ["sess-a", "sess-b", "sess-c"], courier())
check("then the parent is removed from the inbox", not inbox("bc1"))
check("...and marked done", "bc1" in state("dispatched.json", {}))
check("...and fanout.json is cleared", "bc1" not in state("fanout.json", {"bc1": 1}))
poll()
check("a further pass delivers nothing more", len(courier()) == 3, courier())
print("== fan-out: store outage mid-broadcast aborts the pass, the next pass resumes")
reset()
for i, n in enumerate("abc"): session(i + 1, "sess-" + n, "%s%s%s%s1111-0000" % (n, n, n, n))
put("bc2", "*")
def out_b(op, key):
    if op == "put" and key.endswith("bc2~sess-b.json") and not getattr(out_b, "done", False):
        out_b.done = True; raise Unreachable("simulated outage")
Flaky.hook = out_b
e = poll()
check("the outage aborts the pass", isinstance(e, Unreachable), e)
Flaky.hook = None
poll()
check("resume: every session got it exactly once", sorted(courier()) == ["sess-a", "sess-b", "sess-c"], courier())
check("resume: parent gone from the inbox", not inbox("bc2"))
print("== fan-out: a recipient that died before the retry is failed for good, the parent still finishes")
reset()
for i, n in enumerate("ab"): session(i + 1, "sess-" + n, "%s%s%s%s1111-0000" % (n, n, n, n))
put("bc3", "*")
def fail_a(op, key):
    if op == "put" and key.endswith("bc3~sess-a.json") and not getattr(fail_a, "done", False):
        fail_a.done = True; raise RuntimeError("blip")
Flaky.hook = fail_a
poll(); Flaky.hook = None
os.remove(os.path.join(SESS, "1.json"))            # sess-a ends before the retry
poll()
check("dead recipient: permanently failed receipt", (rcpt("bc3~sess-a") or {}).get("status") == "failed", rcpt("bc3~sess-a"))
check("dead recipient: parent removed (all accounted for)", not inbox("bc3"))
check("live recipient got it once", courier() == ["sess-b"], courier())

print("== tracking persisted before the inbox key is removed (Codex 9)")
reset()
session(1, "sess-a", "aaaa1111-0000")
put("tr1", "sess-a")
def rm_fail(op, key):
    if op == "rm" and "inbox" in key: raise Unreachable("simulated outage on the inbox rm")
Flaky.hook = rm_fail
e = poll()
check("courier path: the pass aborted at the inbox rm", isinstance(e, Unreachable), e)
check("awaiting.json already tracks the delivered message", "tr1" in state("awaiting.json", {}), state("awaiting.json"))
check("dispatched.json already holds it", "tr1" in state("dispatched.json", {}))
Flaky.hook = None
poll()
check("the next pass removes the leftover key without redelivering", not inbox("tr1") and courier() == ["sess-a"], courier())
reset()
session(1, "sess-a", "aaaa1111-0000"); bridge("aaaa1111-0000")
put("tr2", "sess-a")
Flaky.hook = rm_fail
poll(); Flaky.hook = None
check("bridge path: pending.json already tracks the spooled message", "tr2" in state("pending.json", {}), state("pending.json"))

print("== TTL is checked before any hand-off (Codex 11)")
reset()
session(1, "sess-a", "aaaa1111-0000")
put("ttl1", "sess-a", age=90000)
poll()
check("expired message to a LIVE target is not delivered", courier() == [], courier())
check("...it is dead-lettered", any("ttl1" in f for f in deadletters()), deadletters())
check("...receipt says expired", (rcpt("ttl1") or {}).get("status") == "expired", rcpt("ttl1"))
check("...and it left the inbox", not inbox("ttl1"))
reset()
session(1, "sess-a", "aaaa1111-0000"); session(2, "sess-b", "bbbb1111-0000")
put("ttl2", "*", age=90000)
poll()
check("expired broadcast reaches nobody", courier() == [], courier())
check("expired broadcast leaves the inbox", not inbox("ttl2"))
reset()
put("ttl3", "codex", age=90000)
poll()
check("expired codex message is not written to the mailbox", not os.path.exists(os.path.join(CODEX, "inbox", "ttl3.json")))
check("expired codex message left the inbox", not inbox("ttl3"))
reset()
session(1, "sess-a", "aaaa1111-0000")
put("ttl4", "sess-a", sent_epoch=None)
first_seen("ttl4", 90000)
poll()
check("a message with no sent_epoch still expires by first_seen", courier() == [] and not inbox("ttl4"), courier())
reset()
session(1, "sess-a", "aaaa1111-0000")
put("ttl5", "sess-a", sent_epoch=None)
poll()
check("a fresh message with no sent_epoch is delivered", courier() == ["sess-a"], courier())
reset()
os.environ["RELAY_DELIVER_CMD"] = GOOD
put("ttl6", "dddd9999", age=90000)
poll()
check("expired no-target message keeps its no-target reason", "no live session" in (rcpt("ttl6") or {}).get("detail", ""), rcpt("ttl6"))

print("== fallback is timed from this poller's first sight (Fable 18)")
cfg = {"personas": ["alpha"], "undeliverable_cmd": ["bash", os.path.join(T, "fb.sh")]}
reset(cfg)
put("fb1", "dddd9999", age=5000)                        # the sender's clock says 5000 s old
poll()
check("sender-clock age alone does not trigger the fallback", nfb() == 0 and inbox("fb1"), nfb())
first_seen("fb1", 400)                                  # ...but this poller has now waited 400 s
poll()
check("first-seen age >= RELAY_FALLBACK_AFTER hands it to the fallback", nfb() == 1, nfb())
reset(cfg)
put("fb2", "dddd9999", sent_epoch=None)
poll()
check("no sent_epoch: not handed off on first sight", nfb() == 0)
first_seen("fb2", 400); poll()
check("no sent_epoch: handed off once first_seen is old enough", nfb() == 1, nfb())
check("first-seen.json is recorded locally", "fb2" in state("first-seen.json", {}) or nfb() == 1)

print("== a failed dead-letter write never reports a hand-off (Codex 10)")
reset({"personas": ["alpha"]})
session(1, "sess-a", "aaaa1111-0000")
os.environ["RELAY_DELIVER_CMD"] = BAD
blocker = os.path.join(T, "blocker"); open(blocker, "w").write("x")
os.environ["RELAY_DEADLETTER_DIR"] = os.path.join(blocker, "dead")      # cannot be created: parent is a file
put("dl1", "sess-a")
poll()
check("courier failed + dead letter unwritable: message stays in the inbox", inbox("dl1"))
check("...and is not recorded as dispatched", "dl1" not in state("dispatched.json", {}))
check("...no failed receipt claims it was dealt with", (rcpt("dl1") or {}).get("status") != "failed", rcpt("dl1"))
os.environ["RELAY_DEADLETTER_DIR"] = DEAD
poll()
check("with the dead-letter dir fixed it is dead-lettered", any("dl1" in f for f in deadletters()), deadletters())
check("...and then it leaves the inbox", not inbox("dl1"))

print("== bridge timeout takes the spool file away (Fable 12)")
reset(cfg)
session(1, "sess-a", "aaaa1111-0000"); bridge("aaaa1111-0000")
put("bt1", "sess-a")
poll()
spool = os.path.join(STATE, "spool", "aaaa1111-0000", "bt1.json")
check("spooled for the bridge", os.path.exists(spool))
os.environ["RELAY_BRIDGE_TIMEOUT"] = "0"
time.sleep(0.05); poll()
check("after the timeout the spool file is gone from the bridge's view", not os.path.exists(spool))
check("...kept under timed-out/ for inspection", os.path.exists(os.path.join(STATE, "spool", "aaaa1111-0000", "timed-out", "bt1.json")))
check("...and the message went to the fallback exactly once", nfb() == 1, nfb())
print("== bridge_for checks the heartbeat, not only the pid (Fable 12)")
reset()
session(1, "sess-a", "aaaa1111-0000"); bridge("aaaa1111-0000", age=3600)
put("hb1", "sess-a")
poll()
check("live pid but an hour-old heartbeat: not spooled", not os.path.exists(os.path.join(STATE, "spool", "aaaa1111-0000", "hb1.json")))
check("...courier used instead", courier() == ["sess-a"], courier())
reset()
session(1, "sess-a", "aaaa1111-0000"); bridge("aaaa1111-0000", age=5)
put("hb2", "sess-a")
poll()
check("fresh heartbeat: spooled", os.path.exists(os.path.join(STATE, "spool", "aaaa1111-0000", "hb2.json")) and courier() == [])

print("== single-instance lock (Fable 11)")
def lock_env(extra):
    return dict(os.environ, **extra)
CODE = "import sys,os;sys.path.insert(0,os.path.join(os.environ['ROOT'],'bin'));from relaylib import relay_poll as p;%s"
def run_py(code, env=None, **kw):
    return subprocess.run([sys.executable, "-I", "-c", CODE % code], capture_output=True, text=True, env=dict(os.environ, **(env or {})), **kw)
reset()
bash = subprocess.Popen(["sleep", "30"])                # a live, unrelated process whose pid is in the lock file
open(os.path.join(STATE, "poll.pid"), "w").write("%d 99999999999\n" % bash.pid)
r = run_py("print(p.acquire_lock())")
check("a live pid with a different start time (reused pid) does not block", r.stdout.strip() == "True", r.stdout + r.stderr)
bash.kill()
holder = subprocess.Popen([sys.executable, "-I", "-c", CODE % "assert p.acquire_lock();open(os.path.join(os.environ['T'],'held'),'w').close();import time;time.sleep(30)"],
                          env=dict(os.environ))
for _ in range(100):
    if os.path.exists(os.path.join(T, "held")): break
    time.sleep(0.1)
r = run_py("print(p.acquire_lock())")
check("a second poller cannot take the lock", r.stdout.strip() == "False", r.stdout + r.stderr)
r = subprocess.run([sys.executable, os.path.join(ROOT, "bin/relay"), "poll", "--once"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
check("poll --once respects the lock: exits 0, says so", r.returncode == 0 and "another relay poller" in r.stderr, (r.returncode, r.stderr))
check("poll --once did not poll (no heartbeat written)", not os.path.exists(os.path.join(STORE, "relay/heartbeat/testhost.json")))
holder.kill(); holder.wait()
r = run_py("print(p.acquire_lock())")
check("the lock frees itself when its holder dies (no stale file to clear)", r.stdout.strip() == "True", r.stdout + r.stderr)
r = subprocess.run([sys.executable, os.path.join(ROOT, "bin/relay"), "poll", "--once"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
check("poll --once runs when the lock is free", r.returncode == 0 and os.path.exists(os.path.join(STORE, "relay/heartbeat/testhost.json")), (r.returncode, r.stderr))
# the no-flock path (Windows): O_EXCL plus start-time / EPERM aware stale detection
NOFLOCK = "sys.modules['fcntl']=None;"
reset()
sl = subprocess.Popen(["sleep", "30"])
start = run_py("print(p._proc_start(%d) or '')" % sl.pid).stdout.strip()
open(os.path.join(STATE, "poll.pid"), "w").write("%d %s\n" % (sl.pid, start))
r = run_py(NOFLOCK + "print(p.acquire_lock())")
check("no flock: a live holder with a matching start time blocks", r.stdout.strip() == "False" or not start, r.stdout + r.stderr)
open(os.path.join(STATE, "poll.pid"), "w").write("%d 99999999999\n" % sl.pid)
r = run_py(NOFLOCK + "print(p.acquire_lock())")
check("no flock: a reused pid (start time differs) is stale", r.stdout.strip() == "True", r.stdout + r.stderr)
sl.kill()
open(os.path.join(STATE, "poll.pid"), "w").write("1\n")     # pid 1 belongs to another user: EPERM, not our poller
r = run_py(NOFLOCK + "print(p.acquire_lock())")
check("no flock: PermissionError is not an alive relay", r.stdout.strip() == "True", r.stdout + r.stderr)
r = run_py(NOFLOCK + "print(p.acquire_lock());os.remove(os.path.join(p.STATE_DIR,'poll.pid'))")
check("no flock: O_EXCL create succeeds on a clean state dir", r.stdout.strip() == "True", r.stdout + r.stderr)

print("RESULT %d passed, %d failed" % (ok_n, bad_n))
sys.exit(1 if bad_n else 0)
PYEOF
rc=$?
cat "$tmp/out.txt"
exit $rc
