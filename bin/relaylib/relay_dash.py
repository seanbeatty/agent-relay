"""relay dash: the one-glance status document (schema relay-dash/1, documented in docs/relay.md).
Reads the store, writes <state>/dash.json."""
import calendar
import json
import os
import time

from relaylib import config, session_inbox
from relaylib.clock import now_iso_local_offset as now_iso
from relaylib.relay_transport import (ESCALATE_AFTER_MIN, HEARTBEAT_STALE, Unreachable, age_min, host_name,
                                     save_state_json, state_json)

TERMINAL = ("read", "failed", "expired", "unread", "fallback")
STUCK_MIN = {"queued": 10, "no-target": 30, "no-bridge": 30, "delivered": 60, "queued-for-codex": 240}


def rec_times(rec, now):
    """(sent, last-change) epochs for a receipt. v1 receipts have no events: use `at` and the id's timestamp."""
    ev = rec.get("events") or []

    def parse(v):
        for f in ("%Y-%m-%dT%H:%M:%S%z", "%Y%m%dT%H%M%S"):
            try:
                t = time.strptime(v, f)
                return calendar.timegm(t) - (t.tm_gmtoff or 0) if "%z" in f else calendar.timegm(t)   # ids are UTC
            except (TypeError, ValueError):
                continue
        return None
    idt = parse(str(rec.get("id") or "")[:15])
    last = (ev[-1].get("epoch") if ev else None) or parse(rec.get("at")) or idt or now
    sent = rec.get("sent_epoch") or (ev[0].get("epoch") if ev else None) or idt or last
    return sent, last


def read_epoch(rec):
    return next((e.get("epoch") for e in (rec.get("events") or []) if e.get("status") == "read"
                 and e.get("epoch")), None)


def _sent(o):
    ev = o.get("events") or []
    return o.get("sent_epoch") or (ev[0].get("epoch") if ev else None)


def _from_names(frm):
    """The names a receipt's `from` can be matched by. Real senders sign `<agent>/<session-name>@<host>
    (session xxxxxx)` (bin/relay cmd_send); older or scripted ones use a bare session name. Returns the lowercase
    full string, the part before '@', and the session name (after the first '/') so any of them can match."""
    frm = (frm or "").strip().lower()
    out = {frm} if frm else set()
    head = frm.split("@", 1)[0].strip()
    if head:
        out.add(head)
        if "/" in head:
            out.add(head.split("/", 1)[1].strip())
    return out


def has_reply(rec, others, since):
    """True if some other receipt is a message back to this one's sender (their session id, or their
    name) from the same host and from the target, sent after the read. Derived from receipts only; a note on a message board or any
    out-of-band answer is not visible here."""
    sid, name, fhost = rec.get("from_sid"), (rec.get("from") or "").lower(), rec.get("from_host")
    for o in others:
        if o is rec or o.get("id") == rec.get("id"):
            continue
        t = _sent(o)
        if t is None or t < since:
            continue
        if fhost and o.get("host") != fhost:
            continue
        # the reply must come from the one we sent to (by its address or its resolved session name)
        frm = _from_names(o.get("from"))
        if frm and not frm & {(rec.get("to") or "").lower(), (rec.get("target") or "").lower()} - {""}:
            continue
        to = o.get("to") or ""
        if (sid and to == sid) or (name and to.lower() == name):
            return True
    return False


def no_reply_min(rec, others, now):
    """Minutes since READ when the message was read, nobody answered and the threshold
    (config read_no_reply_min, default 20) has passed; else None. READ stays a fact: this is a flag."""
    if rec.get("status") != "read" or rec.get("acked"):
        return None
    r = read_epoch(rec)
    if r is None:
        return None
    mins = age_min(r, now)
    if mins < config.read_no_reply_min() or has_reply(rec, others, r):
        return None
    return mins


def _target_session(rec):
    """The one live registry record on this host that is the message's target, else None. Another host's
    registry is not readable from here, and an ambiguous or missing name is unknown, not a guess."""
    if rec.get("host") != host_name():
        return None
    to = (rec.get("target") or rec.get("to") or "")
    hits = [r for r in session_inbox.registry(os.environ.get("RELAY_SESSIONS_DIR"),
                                              os.environ.get("RELAY_ASSUME_ALIVE") == "1")
            if to and (r.get("sessionId") == to or (r.get("name") or "").lower() == to.lower())]
    return hits[0] if len(hits) == 1 else None


def _on_prompt(s):
    st = str(s.get("status") or "").lower()
    return bool(s.get("waitingFor")) or any(w in st for w in ("wait", "permission", "needs", "input", "blocked"))


def stalled_reason(rec, others, now):
    """Why a READ message is stalled, or None. From the target's registry record (status, statusUpdatedAt):
    on a permission prompt (any wait/needs-input status or a waitingFor field), or busy with no status change
    for config stalled_busy_min. Only when read, unanswered and the target is one known live session on this host."""
    if rec.get("status") != "read" or rec.get("acked"):
        return None
    r = read_epoch(rec)
    if r is None or has_reply(rec, others, r):
        return None
    s = _target_session(rec)
    if s is None:
        return None
    since = age_min(float(s.get("statusUpdatedAt") or s.get("updatedAt") or 0) / 1000.0, now)
    if _on_prompt(s):
        what = s.get("waitingFor") or s.get("status")
        return f"target is waiting on a permission prompt ({str(what)[:40]}) for {since} min"
    mins = age_min(r, now)
    limit = config.stalled_busy_min()
    if str(s.get("status") or "").lower() == "busy" and since >= limit and mins >= limit:
        # statusUpdatedAt moves only when the status flips, so a long busy turn that is making tool calls
        # looks frozen; the transcript's mtime is the progress signal when there is one (review round 4).
        tp = session_inbox.transcript_for(str(s.get("sessionId")), os.environ.get("RELAY_PROJECTS_DIR"))
        if tp:
            try:
                if age_min(os.path.getmtime(tp), now) < limit:
                    return None
            except OSError:
                pass
        return f"target busy with no progress for {since} min"
    return None


def words_for(rec, hb_age, now, others=()):
    """(state words, stuck?) for one receipt. Plain words; red only for stuck or urgent."""
    s = rec.get("status")
    to, host = rec.get("to"), rec.get("host")
    ev = rec.get("events") or []
    sent, last = rec_times(rec, now)
    since = age_min(last, now)
    total = age_min(sent, now)
    v1 = not ev
    limit = STUCK_MIN.get(s)
    if v1 and s == "delivered":
        limit = None          # a v1 poller never records a read, so "unread" would be a guess
    if rec.get("urgent") and s in ("queued", "no-target", "no-bridge", "delivered"):
        limit = min(limit or 999, float(rec.get("escalate_after_min", ESCALATE_AFTER_MIN)))
    stuck = s in ("failed", "expired", "unread", "ambiguous") or (limit is not None and total >= limit)
    if s == "queued":
        if hb_age is None:
            w = f"waiting {total} min: no poller on {host} has ever checked in"
        elif hb_age > HEARTBEAT_STALE:
            w = f"waiting {total} min: the {host} poller has been silent {age_min(now - hb_age, now)} min"
        else:
            w = f"queued {total} min, the {host} poller should pick it up within a minute"
    elif s == "no-target":
        w = f"waiting {total} min for a session named {to} on {host} (none is running)"
    elif s == "no-bridge":
        w = f"waiting {total} min: {to} has no relay bridge and the courier is off"
    elif s == "queued-for-codex":
        w = f"in the {host} Codex mailbox {since} min, waiting for Codex to run `relay inbox`"
    elif s == "ambiguous":
        w = f"stuck: several sessions on {host} match {to}; resend by session name"
    elif s == "delivered":
        via = next((e.get("via") for e in ev if e.get("status") == "delivered"), None)
        w = (f"delivered {since} min ago by an old poller (whether it was read is not tracked)" if v1 else
             f"delivered{' by courier' if via == 'courier' else ''}, unread {since} min")
    elif s == "read":
        nr = no_reply_min(rec, others, now)
        w = "read" if nr is None else f"read, no reply {nr} min"
        sr = stalled_reason(rec, others, now)
        if sr:
            w, stuck = f"STALLED: read {age_min(read_epoch(rec), now)} min ago, no reply; {sr}", True
    elif s == "fanout":
        w = rec.get("detail", "sent to every live session")
        stuck = False
    elif s == "failed":
        w = "failed: resend by hand (" + (rec.get("detail") or "")[:60] + ")"
    elif s == "expired":
        w = f"expired: no session named {to} came up on {host} within 24 h"
    elif s == "fallback":
        w = "undeliverable: handed to the undeliverable fallback (" + (rec.get("detail") or "")[:60] + ")"
        stuck = False
    elif s == "rerouted":
        w = f"re-routed to {rec.get('target')}, delivery in progress"
    elif s == "unread":
        w = "delivered but never read (stopped watching after 24 h)"
    else:
        w = s or "unknown"
    return w, stuck


def status_words(name, v, now):
    """Plain words for a status file's fields. Understands the usual shipper fields (enabled,
    last_ok_epoch, last_result, last_error, backlog_bytes); anything else is simply not mentioned."""
    if not isinstance(v, dict):
        return f"{name}: not set up on this host"
    if not v.get("enabled", True):
        return f"{name}: off"
    ok_age = age_min(v["last_ok_epoch"], now) if v.get("last_ok_epoch") else None
    w = (f"{name}: could not reach the store (" + (v.get("last_error") or "")[:60] + ")"
         if v.get("last_result") == "unreachable" else
         f"{name}: shipped {ok_age} min ago" if ok_age is not None else f"{name}: never shipped")
    if v.get("backlog_bytes"):
        w += f", {int(v['backlog_bytes']) // 1024} KB waiting"
    return w


def build_dash(st, cache=None):
    """The relay status document (schema relay-dash/1, documented in docs/relay.md)."""
    now = time.time()
    cache = cache if cache is not None else {}
    doc = {"schema": "relay-dash/1", "generated_at": now_iso(), "generated_epoch": now,
           "generated_by": host_name(), "store": {"reachable": True, "error": None},
           "hosts": [], "messages": [], "urgent_open": []}
    try:
        hb_keys = st.ls("relay/heartbeat/")
        rkeys = st.ls("relay/receipts/")
        ukeys = st.ls("relay/urgent/")
    except (Unreachable, RuntimeError) as e:
        doc["store"] = {"reachable": False, "error": str(e)[:200]}
        doc["summary"] = "cannot reach the relay store from " + host_name() + ": nothing below is current"
        return doc
    hb_age = {}
    for k in hb_keys:
        try:
            hb = json.loads(st.get(k) or "{}")
            float((hb or {}).get("epoch", 0))
        except (ValueError, TypeError, AttributeError):
            continue                      # a malformed heartbeat never takes the dash down
        if not isinstance(hb, dict):
            continue
        h = hb.get("host") or k.rsplit("/", 1)[-1][:-5]
        age = max(0, now - float(hb.get("epoch", 0)))
        hb_age[h] = age
        if age <= HEARTBEAT_STALE:
            poller = f"alive, checked in {age_min(now - age, now)} min ago"
        else:
            poller = f"DOWN or cut off from the store: last seen {age_min(now - age, now)} min ago"
        extra = {}
        for sf in config.status_files():
            n = sf["name"]
            extra[n] = hb.get(n)
            extra[n + "_words"] = status_words(n, hb.get(n), now)
        doc["hosts"].append({"host": h, "heartbeat_age_s": int(age), "poller_ok": age <= HEARTBEAT_STALE,
                             "poller": poller, "version": hb.get("version", 1), "bridges": hb.get("bridges"),
                             "escalation": bool(hb.get("escalation")), **extra,
                             "last_outage": hb.get("last_outage")})
    cutoff = time.strftime("%Y%m%dT%H%M%S", time.gmtime(now - 48 * 3600))
    loaded = []
    recent = [k for k in rkeys if k.rsplit("/", 1)[-1] >= cutoff][-60:]
    for k in recent:
        rec = cache.get(k)
        if rec is None or rec.get("status") not in TERMINAL:
            try:
                rec = json.loads(st.get(k) or "{}")
            except Exception:
                continue
            if isinstance(rec, dict) and rec.get("status") in TERMINAL:
                cache[k] = rec
        if isinstance(rec, dict):
            loaded.append((k, rec))
    others = [r for _, r in loaded]
    for k, rec in loaded:
        rid = k.rsplit("/", 1)[-1][:-5]
        w, stuck = words_for(rec, hb_age.get(rec.get("host")), now, others)
        doc["messages"].append({"rid": rid, "id": rec.get("id"), "short": (rec.get("id") or "")[-6:],
                                "from": rec.get("from"), "to": rec.get("to"), "host": rec.get("host"),
                                "target": rec.get("target"), "status": rec.get("status"),
                                "urgent": bool(rec.get("urgent")), "stuck": stuck, "words": w,
                                "no_reply": no_reply_min(rec, others, now) is not None,
                                "stalled": stalled_reason(rec, others, now),
                                "age_min": age_min(rec_times(rec, now)[0], now),
                                "fanout_of": rid.split("~")[0] if "~" in rid else None})
    who = config.who()
    pagers = [h["host"] for h in doc["hosts"] if h["escalation"] and h["poller_ok"]]
    for k in ukeys:
        try:
            m = json.loads(st.get(k) or "{}")
        except ValueError:
            continue
        if not isinstance(m, dict):
            continue                      # a malformed urgent marker is skipped, not fatal
        pages = [p for p in (m.get("pages") or []) if isinstance(p, dict)] if isinstance(m.get("pages"), list) else []
        if pages:
            pw = f"{who} paged: " + ", ".join(f"{p.get('kind')} {p.get('status')}" for p in pages)
        elif not pagers:
            pw = "NOBODY WILL BE PAGED: no live poller has an escalation channel"
        else:
            pw = f"pages {who} via {', '.join(pagers)} after {m.get('escalate_after_min')} min unread"
        doc["urgent_open"].append({"rid": m.get("rid"), "to": m.get("to"), "host": m.get("host"),
                                   "paging": pw,
                                   "age_min": age_min(m.get("sent_epoch", now), now),
                                   "escalate_after_min": m.get("escalate_after_min"),
                                   "pages": [{"kind": p.get("kind"), "status": p.get("status"),
                                              "at": p.get("at")} for p in pages]})
    doc["messages"].sort(key=lambda m: (not m["stuck"], not m["urgent"], m["age_min"]))
    nst = sum(1 for m in doc["messages"] if m["stuck"])
    nnr = sum(1 for m in doc["messages"] if m["no_reply"])
    nsl = sum(1 for m in doc["messages"] if m["stalled"])
    down = [h["host"] for h in doc["hosts"] if not h["poller_ok"]]
    doc["summary"] = ", ".join(x for x in [
        f"{nst} stuck" if nst else "nothing stuck",
        f"{nsl} stalled" if nsl else "",
        f"{nnr} read, no reply" if nnr else "",
        ("poller down: " + ", ".join(down)) if down else "all pollers alive",
        f"{len(doc['urgent_open'])} urgent open" if doc["urgent_open"] else ""] if x)
    return doc


def write_dash(st):
    cache = state_json("dash-cache.json", {})
    doc = build_dash(st, cache)
    save_state_json("dash.json", doc)
    if doc["store"]["reachable"]:
        save_state_json("dash-cache.json", {k: v for k, v in cache.items()
                                             if k.rsplit("/", 1)[-1] >= time.strftime(
                                                 "%Y%m%dT", time.gmtime(time.time() - 3 * 86400))})
    return doc
