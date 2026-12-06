# relay: design notes

`bin/relay` sends a message to a live Claude Code session on another machine without Remote Control.
Both ends need only outbound https to a private S3-compatible bucket (through `bin/fileshare`).
Nothing in it depends on a particular harness: the only optional inputs are the config file and the
environment variables listed in the README.

## Why not something simpler

- **Remote Control** drops, and a session on a machine nobody is at then has no way in.
- **Writing to a session's inbox pipe** works only for a process holding that session's own messaging token.
  A poller is a different process, so each session runs its own tiny bridge (`relay-inbox`, started from a
  SessionStart/Stop hook) that posts spooled messages into its own inbox with its own token. Zero model calls.
- **No bridge?** A headless `claude -p` "courier" delivers it (one small model call per message on the
  subscription). Set `RELAY_COURIER_FALLBACK=0` to wait for a bridge instead.
- The per-session `*.key` peer-credential files in `~/.claude/sessions` are in a format we do not own;
  relay never reads them.

## Flow

```
sender                                    receiver (poller on the target host)
relay send <host> <to> "text"   -> R2 ->  relay poll  (every 30 s)
  relay/inbox/<host>/<id>.json              resolves <to> to ONE live session (~/.claude/sessions/*.json)
                                            delivers: bridge spool, else courier
                                            writes relay/receipts/<id>.json, deletes the inbox copy
```

A receipt is an event list: `queued -> delivered -> read`, or `no-target`, `ambiguous`, `no-bridge`,
`failed`, `expired`, `unread`. READ means the message id appears in the target's transcript as a consumed,
non-sidechain user turn; the poller checks each pass. `relay status <id>` prints the timeline and never
presents delivered-but-unread as success.

## What the receiver sees

A cross-session message prefixed `[relay from <sender> ...]`. Sessions treat that as a teammate's request,
never as the operator's approval, so relay cannot launder permissions: anything gated still needs the
operator typing in that session. It also cannot revive a dead login: a courier needs the target's `claude`
to be authenticated.

## Silence is not a result

- Every message gets a receipt. No receipt means the poller has not run.
- Each poller writes `relay/heartbeat/<host>.json` every 5 minutes. `relay send` warns (and exits 4,
  printing `NOT DELIVERED YET`) when the target host has no heartbeat or one older than 10 minutes. It still
  queues, and delivers when the host returns.
- "Could not reach the store" exits 3 and says so; it is never an empty inbox.
- A message that ends failed / expired / unread / no-target / no-bridge, or sits queued past
  `RELAY_NOTIFY_AFTER` (30 min) behind a dead host, makes any live poller send the original sender's
  session one `[relay delivery failure]` notice (receipt.notified), so a sender is told even if it forgot.

## Broadcast, urgent, dash

- `<host>` may be `all` (every host with a heartbeat) or a comma list: one message id, one receipt per host
  (`<id>.<host>`). `<to>` may be `*`: every live named session on that host, one sub-receipt each
  (`<rid>~<name>`).
- `--urgent` jumps the receiving queue and writes `relay/urgent/<rid>.json`. Every poller checks those, so a
  message to a dead host still escalates from a live one, up the page ladder (README, "Config", the `escalation` key). With no
  ladder configured there is no channel, and the heartbeat and `relay dash` say so.
- `relay dash [--json]` is the one-glance status (schema `relay-dash/1`); the poller keeps
  `<state>/dash.json` current.
- **Read, no reply.** READ means the target consumed the message, not that it answered. A message that is
  READ with no reply after `read_no_reply_min` minutes (config key, default 20) shows as
  `read, no reply N min` in `relay dash` (message field `no_reply`: true, `status` still `read`, summary
  "N read, no reply") and as `READ, NO REPLY Nm` / `verdict: READ, NO REPLY ...` in `relay status`. A reply is
  any later receipt, from the target, addressed to the sender's session or name on the sender's host
  (`relay reply` does this). Derived from receipts only: a post on a message board or a reply by another route is not
  visible, so for a message that expects no answer this flag is just noise. It is not "stuck".
- **Stalled.** A READ, unanswered message whose target is one live session on this host and, in the native
  session registry (`<sessions>/<pid>.json`), is waiting on a permission prompt (a `waitingFor` field, or a
  status containing wait / permission / needs / input / blocked) is STALLED at once; one that is `busy` with
  no status change for `stalled_busy_min` minutes (config key, default 30) is STALLED too. Shown as
  `STALLED: ...` in `relay dash` (message field `stalled`: the reason, else null; counted as stuck, summary
  "N stalled") and `verdict: STALLED` in `relay status`. READ stays a fact. Another host's registry is not
  readable, so a target there is never flagged; an idle target stays "read, no reply". The prompt status
  names are matched loosely because the registry has only been observed with idle / busy / shell.

## Reply without guessing

Every delivered header carries `reply-to <host>/<sid8>` and a `relay reply <id> "<text>"` line. `relay reply`
reads `from_host`/`from_sid` off the message's receipt and sends to that full session id. An unknown id or a
sender with no session id is an error and nothing is sent (a reply addressed to a bare name once went out as
`*` to several sessions).

## Codex

`relay send <host> codex[:label] "text"` queues for Codex: the poller moves it to `<RELAY_CODEX_DIR>/inbox`.
Codex shells sign as `codex@<host>` and, with no network (a workspace-write sandbox), spool sends and
receipts to `<dir>/outbox` for the poller to upload. The directory must be writable by the Codex sandbox
(default `~/relay-codex`).

## Config hook points

Everything environment-specific is a hook point filled by the optional config file, so the repo carries no
site knowledge: agent names, host aliases, periodic child commands ("ticks"), status files to publish in the
heartbeat, and who an escalation pages. Schema and defaults are in the README and `bin/relaylib/config.py`.

## Running the poller

Run `relay poll` under whatever your OS uses to keep a process alive (launchd, systemd, Task Scheduler). It
takes a single-instance lock per host, so a second copy exits quietly. It does not reload code: after
updating the repo, restart the poller or it keeps running the old version. Messages queued while it is down
are delivered when it returns (until `RELAY_TTL`, default 24 h).
