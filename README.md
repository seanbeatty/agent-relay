# agent-relay

Tools for Claude Code sessions on different machines, built on a private S3-compatible bucket.
They depend on Claude Code and on nothing else: no particular harness, hostnames, agent names or
config repo. Anything site-specific is optional config (see [Config](#config)).

| Part | What |
|---|---|
| `bin/fileshare` | Move files through the bucket with sha256 verification. Standalone. |
| `bin/relay` | Message a live Claude Code session on another machine. Needs `bin/fileshare` next to it (or `RELAY_FILESHARE`). Python 3.8+. |
| `bin/relay-inbox` | Per-session bridge, started from a SessionStart/Stop hook, so delivery needs no model call. |
| `bin/pad` | One shared clipboard slot between machines. |

Design notes: `docs/relay.md`. Tests: `tests/run.sh` (offline, no credentials).

## Quickstart

Per machine, in this order:

1. **Bucket env.** Write `${XDG_CONFIG_HOME:-~/.config}/fileshare/env` (mode 600; keys listed under [fileshare Configuration](#configuration)).
   Use a bucket and an API key used by nothing else, scoped to that bucket (see Trust model).
2. `bin/fileshare check` verifies the credentials and reachability and writes nothing.
3. `bin/relay-install-service` (see [Keep the poller running](#keep-the-poller-running)) installs the per-host poller. Run
   the printed launchctl/systemctl/Task Scheduler command to start it.
4. **Hook.** Register `relay-inbox ensure` as a SessionStart and Stop hook in the Claude Code settings (yours to make).
   Example for `~/.claude/settings.json` (use the absolute path of your checkout):

   ```json
   {
     "hooks": {
       "SessionStart": [{"hooks": [{"type": "command", "command": "/path/to/relay/bin/relay-inbox ensure"}]}],
       "Stop":         [{"hooks": [{"type": "command", "command": "/path/to/relay/bin/relay-inbox ensure"}]}]
     }
   }
   ```

5. **Name your sessions.** relay addresses a session by its name. A session with no name is invisible to it: start it with
   `claude --name <name>` or run `/rename <name>` inside it. `relay sessions`, `relay ls` and `relay resolve` print a
   note whenever live sessions are being skipped for want of a name.
6. **Check it.** From any machine: `relay check <host> <session-name> --require-bridge`. It sends a canary, waits for the
   target to read it, and exits 0 only if the message went through the zero-model bridge. Exit 7 means it was delivered
   another way (the headless `claude -p` courier, one model call per message): the hook is not registered, or the session
   has no messaging socket or token. `relay-inbox ensure` never blocks a turn, so on those it logs to
   `<state>/relay.log` and exits 0 without starting a bridge; `relay-inbox status` lists the bridges that are running.
   Without the flag the same check passes on the courier too, so use the flag to confirm the zero-model path.

## Trust model

Whoever can write to the bucket can prompt every session that relay can reach, as if they were the operator.
Bridge-delivered text is posted into the session as a user message. Receipts, acks, `reply` addresses and the
`attest` field are unsigned data in the same bucket (the attest is dropped unless HMAC-signed, see Attest), so a bucket writer can forge any of them (the ingest checks
below stop path escapes, malformed envelopes and forged header lines, not a forged but well-formed message).
Anything a delivered message asks for is still subject to that session's own permission prompts and gates, but do not rely
on that as a security boundary.

So: keep the bucket private, give it keys used by nothing else and scoped to that bucket, and give write access only to
machines whose sessions you would let prompt each other. Do not share the bucket with people you would not let type into
your sessions.

## Tested with, and what relay relies on

Tested with Claude Code 2.1.330 (`claude --version`), macOS and Linux, Python 3.8+. `relay check` records
the `claude` version in `<state>/checks.log` on every run, so the first non-READ line after an upgrade shows what broke.

relay uses internals that Claude Code does not document or promise to keep; a Claude Code update can break any of them:

- `<config>/sessions/<pid>.json` (`<config>` = `$CLAUDE_CONFIG_DIR`, else `~/.claude`): fields `pid`, `sessionId`, `name`,
  `agent`, `cwd`, `status`, `startedAt`, `messagingSocketPath`.
- The per-session messaging socket and token, passed to hooks as `CLAUDE_CODE_MESSAGING_SOCKET` and
  `CLAUDE_CODE_MESSAGING_TOKEN`; the bridge posts into its own session with them.
- Transcripts at `<config>/projects/<cwd-slug>/<sessionId>.jsonl`, read for read receipts: a message counts as read when its relay
  header is in a `user` turn or a mid-turn `queued_command` attachment, optionally behind one `<cross-session-message ...>` wrapper line.
- Headless `claude -p` with the SendMessage tool (the courier, used when a target has no bridge), and its result shape.

## relay

```
relay send [--urgent] [--escalate-after MIN] <host|all|h1,h2> <to|*> <text...>
relay reply <id> <text...>          answer at the sender's exact session (one host + one session id; `*`, lists, `all`, comma hosts and bare persona/session names are refused)
relay status [id]                   receipts: queued -> delivered -> read (or failed, expired, ...)
relay dash [--json] [--write]       hosts, pollers, status files, stuck messages in plain words;
                                      "read, no reply N min" after config read_no_reply_min (default 20)
relay ack <id>                      stop paging about an urgent message (exact id, or a unique prefix of 6+ chars; never a substring)
relay check <host> <to> [--timeout S] [--require-bridge]   live canary round trip, waits for READ; --require-bridge exits 7 unless delivered by the zero-model bridge
relay ls [host] | sessions | resolve <to> [--json]
relay poll [--once] [--interval S]  the receiver loop (one per host; keep it alive with launchd/systemd/...). A second poller, or a
                                   `--once` run while the daemon holds the lock, exits 0 without polling (flock on <state>/poll.pid, released by the OS when the holder dies)
relay inbox [read|ack <id>] [--target codex[:label]] [--host H] [--json] [--brief]   a Codex mailbox
```

`<to>` is a session name, an agent name from config `personas` (if exactly one is live), a session-id
prefix (6+ chars) or `*` (every live named session). Exit codes: 0 ok, 1 error (including a bad config),
2 usage, 3 could not reach the store, 4 queued but the target host's poller looks offline; `relay check` adds 5 delivered but not read, 6 never delivered, 7 `--require-bridge` and delivered another way.
Only a named session can be addressed (see Quickstart, step 5). Message ids start with a UTC timestamp (`20261122T180504-ab12cd`), so they sort the same on every host; ids made before 2026-11-22 used the sender's local time. The state dir stays at `~/.claude/relay` unless `RELAY_STATE_DIR` is set.

### Environment

| Variable | Meaning |
|---|---|
| `RELAY_CONFIG` | JSON config file. The file must then exist. Default `${XDG_CONFIG_HOME:-~/.config}/relay/config.json` (absent is fine). |
| `RELAY_FILESHARE` | Path of `fileshare` (default: next to the script). `FILESHARE_ENV` names its env file. |
| `RELAY_STORE` | `dir:/path` uses a local directory instead of the bucket (tests, single machine). |
| `RELAY_STATE_DIR` | Default `~/.claude/relay`. |
| `RELAY_SESSIONS_DIR` | Default `$CLAUDE_CONFIG_DIR/sessions` (`CLAUDE_SESSIONS_DIR` if set), else `~/.claude/sessions`. |
| `RELAY_PROJECTS_DIR` | Default `$CLAUDE_CONFIG_DIR/projects`, else `~/.claude/projects` (read receipts look here). |
| `RELAY_LOG_MAX_BYTES` | `<state>/relay.log` is moved to `relay.log.1` (one generation kept) when it passes this size. Default 1048576. |
| `RELAY_HOST` | Override this machine's host name. |
| `RELAY_SENDER_NAME` | The agent name messages are signed with. Default `shell`. |
| `RELAY_TTL` | Seconds a message may wait for a target. Default 86400. |
| `RELAY_COURIER_FALLBACK` | `0` = no headless `claude -p` fallback; wait for a bridge. Default 1. |
| `RELAY_DELIVER_CMD` | Replace the courier (tests): gets target and text as two arguments, must exit 0 and print one JSON line on stdout, e.g. `{"success":true,"msg_id":"…","to":"<target>"}`. |
| `RELAY_READ_WINDOW`, `RELAY_BRIDGE_TIMEOUT`, `RELAY_NOTIFY_AFTER` | Seconds; defaults 86400, 300, 1800. |
| `RELAY_ESCALATE_CONFIG`, `RELAY_ESCALATE_AFTER_MIN` | Page ladder file (default `<state>/escalate.json`); minutes before paging, default 15. |
| `RELAY_TICK_EVERY_<NAME>` | Seconds between runs of the config tick named `<NAME>` (upper-cased, non-alphanumerics to `_`). `0` = never. |
| `RELAY_CODEX_DIR`, `RELAY_CODEX_LABEL`, `RELAY_SPOOL_ONLY` | Codex mailbox (default `~/relay-codex`), its label, and spool-only mode for a no-network sandbox. |
| `RELAY_FALLBACK_AFTER`, `RELAY_FALLBACK_RETRY_S` | Seconds an undeliverable message waits before it is re-routed / handed to `undeliverable_cmd` (default 300), and between retries of a failing `undeliverable_cmd` (default 300). |
| `RELAY_PERSONA_CACHE` | Persona cache file (see Re-route). Default: `relay-persona-cache.json` beside `RELAY_STATE_DIR`. |
| `RELAY_ASSUME_ALIVE` | `1` skips the pid check (tests only). |

### Config

One JSON object; every key is optional, and with no file relay has no personas, no aliases, no ticks and
no status files. A file that exists but is not a JSON object, or has a wrongly typed key, is an error
(`relay: bad config: ...`, exit 1), never silently ignored.

```json
{
  "personas": ["alpha", "beta"],
  "host_aliases": {"laptop": "my-laptop-hostname"},
  "ticks": [
    {"name": "backup", "cmd": ["{python}", "~/bin/backup", "tick"], "every_s": 120,
     "timeout_s": 600, "log": true,
     "enabled_if": {"json_file": "~/.backup/state.json", "key": "enabled", "equals": true}}
  ],
  "status_files": [
    {"name": "backup", "path": "~/.backup/state.json", "fields": ["enabled", "last_ok", "backlog_bytes"]}
  ],
  "escalation": {"who": "the on-call", "rungs": [{"kind": "cmd", "cmd": ["/path/to/pager"], "after_min": 0}]},
  "undeliverable_cmd": ["/path/to/handoff"],
  "undeliverable_timeout_s": 60
}
```

- `personas`: lower-case agent names (the registry's `agent` field) addressable as "the one live session of
  that agent". Two live sessions of one agent is `ambiguous`, never a guess.
- `host_aliases`: friendly names canonicalised on send; the poller also drains an alias's inbox.
- `ticks`: child commands the poll loop runs (never under `poll --once`), at most one child per tick at a
  time, never waited on. `every_s` default 60. `timeout_s` default 600: a child older than that is killed;
  `0` never kills. `{python}` is the interpreter running relay; an arg starting with `~` or `$` has `~` and `$VAR` expanded (other args, such as an `sh -c` script, are left alone). `log: true` appends
  output to `<state>/<name>-tick.log`, otherwise it is discarded. `enabled_if` runs the tick only while that
  JSON file holds that value. A configured script path that is not installed is skipped quietly. A failing
  tick only logs; it can never stall the relay.
- `prune_days` (default 14, `0` = never): the poller deletes receipts and `urgent` / `urgent-done` markers whose store-side last-modified time is older than this, at most once an hour (`RELAY_PRUNE_EVERY_S`) and at most 200 objects a run. Heartbeats and inbox objects are never pruned; an open urgent marker older than the limit is pruned too. Without this the bucket grows without bound.
- `status_files`: JSON files written by other tools (`path` is expanded like a tick arg). The heartbeat carries the listed `fields` under
  `<name>`, and `relay dash` shows them as `<name>` and `<name>_words` on each host.
- `escalation`: `who` is wording for "X is paged". `rungs` is the page ladder for `--urgent` messages that
  go unread (otherwise `<state>/escalate.json`): `{"kind":"mailapp","to":"<address>","after_min":N}`
  (macOS Mail.app) or `{"kind":"cmd","cmd":[argv...],"after_min":N}` (argv plus subject and body appended).
  No ladder means no paging channel, and the heartbeat and `relay dash` say so.

### Re-route and the undeliverable fallback

A message that cannot be delivered is not left to expire silently. After 300 s (`RELAY_FALLBACK_AFTER`), counted from when
THIS poller first saw the message (`<state>/first-seen.json`, the poller's own clock), not from the sender's `sent_epoch`:

- **no-target**: the target session id is dead, or a persona has no live session. The poller finds the
  persona of the destination (a configured persona name; else the registry's `agent` field for that name or
  session id, then the poller's persona cache). The registry only holds live sessions, so every poll records
  `sid -> {persona, name, host, last_seen, cwd}` for each live session in `RELAY_PERSONA_CACHE` (default
  `relay-persona-cache.json` next to the state dir), pruned after 7 days. It re-routes only when EXACTLY ONE live session of the SAME persona (not the sender) shares the dead
  target's working directory (cwd, from the registry record or the persona cache). Zero or several candidates, an
  unknown cwd or an unknown persona: no guess, it goes to the fallback.
- **unread**: delivered through a bridge or courier but not seen in the target transcript, AND the target
  session is no longer live: it goes to the fallback and is never re-routed to a sibling (it may have been
  acted on). A live but busy target is only slow and is left alone. Read = the relay header line of a user
  turn or a mid-turn `queued_command` attachment (optionally behind one leading `<cross-session-message ...>` wrapper line) carries the id; the id inside a tool_result does not count.
- **TTL expired** and **courier/bridge failed** go straight to the fallback. The TTL (`RELAY_TTL`, default 24 h) is checked
  before ANY hand-off (bridge, courier, Codex mailbox, broadcast, re-route): a message older than it by the sender's
  `sent_epoch` or by this poller's first sight (a message with no `sent_epoch` expires by first sight alone) is dead-lettered
  and never delivered, even to a live session.
- **Bridge timeout** (`RELAY_BRIDGE_TIMEOUT`, 300 s with no done marker): the spool file is first moved to
  `<state>/spool/<sid>/timed-out/`, then the message goes to the fallback, so a bridge that recovers later cannot post it
  a second time. A bridge counts as live only if its pid is alive AND its heartbeat (`epoch`, every 30 s) is younger than
  `RELAY_BRIDGE_STALE` (120 s); otherwise delivery uses the courier.
- **Delivery state is crash-safe.** `pending.json` and `awaiting.json` are written after each hand-off and before the inbox
  key is removed. A `*` broadcast is tracked per recipient in `<state>/fanout.json`: the parent message is marked done and
  its inbox object removed only when every intended recipient was dispatched or failed for good (its session ended); a retry
  resumes only the missing recipients. If a courier failure cannot be dead-lettered, the hand-off is not reported: the message
  stays in the inbox and is retried.

A message is re-routed at most once (`rerouted_from` is set on the copy); if its second target also dies it goes to
the fallback. Failure notices are never re-routed. Receipt events: `rerouted` (with `rerouted_to`, and the
receipt's `target` becomes the new session) then the usual `delivered` / `read`; or the terminal `fallback`.
The re-routed text starts with a one-line header saying it was re-routed. The original sender gets a notice
(`[relay rerouted]` or `[relay undeliverable]`) through the same path as failure notices.

The fallback is the config key `undeliverable_cmd`: an argv list run as a child (`{python}` and leading `~`/`$`
are expanded as in ticks) with the message as one JSON object on stdin: `id`, `rid`, `to`, `host`, `from`,
`from_sid`, `from_host`, `sent_at`, `text`, `persona` (or null), `kind` (`no-target`, `unread-target-gone`,
`ttl-expired`, `courier-failed`, `bridge-failed`), `reason` and `deadletter_path`. Exit 0 means it took the message: the receipt
becomes `fallback` and the inbox copy is dropped. Any other outcome is logged with its exit status and the
message is kept (still queued, retried every `RELAY_FALLBACK_RETRY_S`; at TTL it expires with the reason). Before anything is removed at TTL or handed to the command, the full message (text included) is written to
`<state>/deadletter/<id>.json` (`RELAY_DEADLETTER_DIR` or config `deadletter_dir`); if that write fails the message
stays. A fallback that exits 0 leaves the dead letter in place, and relay never deletes one. No
`undeliverable_cmd` means the old behaviour plus one log line per message. `undeliverable_timeout_s` (default
60) kills a hung child.

### Untrusted input at ingest

Anyone who can write to the bucket can write an inbox object, so every envelope is checked before it is used.
One validator (`bin/relaylib/validate.py`) runs where a bucket envelope or a Codex outbox entry enters: the poll
queue, the Codex mailbox, the bridge spool write, receipt keys and `dir:` store keys. `id`/`rid` must match
`^[A-Za-z0-9][A-Za-z0-9T.~_-]{0,127}$` (no `..`, no `/`); `id`, `to`, `host`, `text` must be strings;
`sent_epoch` a number. Each filesystem write also checks that its real path stays under the spool, mailbox,
dead-letter or store root, and a store key with a `.`, `..` or empty component is refused.

- An invalid envelope is written verbatim, with the reason, to the dead-letter dir (`invalid-*.json`) and removed
  from the inbox. It never stops the pass: each message, urgent marker and receipt is handled on its own, and
  the urgent pager and sender notices run even if the delivery pass failed.
- A Codex outbox entry that fails validation (bad ids, a sender other than `codex@<host>`, a receipt other than
  `read`) is set aside as `.bad` and never uploaded; an `attest` in it is dropped. The others still upload.
- Header fields interpolated into delivered text (`from`, `sent_at`, `id`, `from_host`, `from_sid`, the
  re-route note) have control characters, newlines and `]` removed, so a field cannot forge a second header or
  attest line. The message body is not altered.
- `fileshare` sends `--path-as-is` to curl and refuses keys with `.`/`..` components.
- `relay ack` takes the exact id, a unique prefix of 6+ characters, or the exact 6+ character short id; an
  ambiguous prefix acks nothing and exits 2.

### Harness hooks

relay is wired in by registering `relay-inbox ensure` as a SessionStart/Stop hook (it reads the hook's JSON
on stdin, and starts a bridge only when the session has a messaging socket and token). That edit to your
Claude Code settings is yours to make. `relay inbox --brief` prints one line of pending Codex mail for a
session-start hook.

## fileshare

Move files between machines through a private bucket. Needs bash, curl >= 7.75 (`--aws-sigv4`),
and `shasum` or `sha256sum`. Works on macOS (bash 3.2), Linux and Git Bash on Windows.

```
fileshare send <file> [remote-name]   upload with its sha256 attached (relay transfer)
fileshare recv <remote-name> [dest]   download, verify the sha256, delete the remote copy ONLY on a match
fileshare put  <file> [remote-name]   upload, no checksum (default name: basename)
fileshare get  <remote-name> [dest]   download (default dest ./<remote-name>)
fileshare ls [--long] [prefix]        list objects (follows every 1000-key page), optionally under a prefix;
                                      --long adds a TAB and LastModified; an empty bucket says so
fileshare rm   <remote-name>          delete an object
fileshare check                       verify credentials and reachability, write nothing
```

`recv` dest: an existing directory or a path ending in `/` means `dest/<object name>`; no dest means
the current directory.

### Exit codes (stable interface)

| Code | Meaning |
|---|---|
| 0 | success |
| 1 | failure: bad config, non-2xx HTTP, checksum mismatch, zero-byte download, missing file |
| 2 | usage |
| 3 | endpoint unreachable (curl itself failed). Never treated as "empty". stderr contains `cannot reach R2/S3 endpoint` |
| 4 | `recv` saved the file but the object had no checksum (uploaded with `put`), so the remote copy was kept |
| 5 | object not found: HTTP 404 on `get`/`rm`/`recv` (not NoSuchBucket). Decided from the status, never from message text; callers must not grep stderr for "404" |
| 6 | `recv` verified and saved the file, but the remote object changed after the download, so it was NOT deleted (a newer upload is kept; receive again) |

`recv` deletes conditionally: it HEADs the object right before the DELETE, keeps it if the ETag differs from the one
it downloaded, and sends the DELETE with `If-Match: <etag>` (412 = changed, kept). A store that rejects `If-Match`
(400/405/501) gets a plain DELETE, which leaves only the HEAD-to-DELETE gap; a server that sends no ETag cannot be
checked and says so on stderr.

The credentials reach curl as a config file on stdin (`--config -`), never on its command line, so they are not
visible in `ps`. (Bash 3.2 backs the here-string with an unlinked 0600 temp file for that instant.) Keys are
percent-encoded per UTF-8 byte (bash 3.2 safe).

An HTTP response with no status is reported as `no HTTP status returned` (exit 1) and should be read as unreachable.

### Configuration

Environment variable `FILESHARE_ENV` names the env file. Default:
`${XDG_CONFIG_HOME:-$HOME/.config}/fileshare/env`.

The env file is plain `KEY=value` lines, sourced by bash:

```
R2_ACCESS_KEY_ID=...
R2_SECRET_ACCESS_KEY=...
R2_BUCKET=...
R2_ACCOUNT_ID=...            # Cloudflare R2: host becomes <id>.r2.cloudflarestorage.com
FILESHARE_ENDPOINT=...       # any S3 endpoint, host[:port] or https://host[:port]; wins over R2_ACCOUNT_ID
FILESHARE_REGION=...         # optional SigV4 region, default "auto"
```

`R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY`, `R2_BUCKET` are required, plus one of `R2_ACCOUNT_ID` or
`FILESHARE_ENDPOINT`. The tool refuses an env file that is not mode 600 or 400 (it holds a secret).
On Windows (MSYS/Cygwin) POSIX mode is meaningless under NTFS, so the check is skipped with a note.
Never commit the env file. Object keys are percent-encoded (RFC 3986) so names with spaces, `+`,
`&`, `#`, `%` sign correctly.

## pad

One shared clipboard slot (`_pad.txt` in the bucket); last write wins, until `pad clear` or the next copy.

```
pad copy [text...]   push: args, else piped stdin, else the system clipboard
pad paste            pull into the system clipboard and print it
pad show             print it, clipboard untouched
pad clear            delete the slot
```

It refuses text that looks like a credential (`--force` overrides). `PAD_FILESHARE` (else `RELAY_FILESHARE`,
else the `fileshare` next to it) names the transport, and `PAD_SLOT` changes the slot name. Clipboard tools:
pbcopy/pbpaste, PowerShell on Windows, wl-clipboard or xclip.

## Keep the poller running

`relay poll` must be kept alive by a service manager. `bin/relay-install-service` renders the template in
`contrib/` (launchd plist on macOS, systemd user unit on Linux, a Task Scheduler PowerShell script on
Windows) into the right per-user place and prints the command to start it. It runs nothing itself unless you
pass `--load`.

```
bin/relay-install-service --dry-run     # show the rendered unit and its target, write nothing
bin/relay-install-service               # write it, then run the printed launchctl/systemctl command
bin/relay-install-service --uninstall   # remove the unit file (stop the service first)
```

Options: `--python PATH`, `--label NAME`, `--path PATH` (the PATH the poller runs with; default is yours, so it
can find `claude` and `bash`). The poller needs the same bucket env as `relay send`; if it comes from a
credential broker, wrap `ExecStart`/`ProgramArguments` in it by editing the written unit. The generated files quote every substituted value for their own syntax: systemd double-quoted words (with `\\`, `"`, `%`, `$` escaped) so paths with spaces work, XML-escaped plist text, and PowerShell single-quoted literals with `'` doubled. On Windows under Git Bash/MSYS the paths are converted with `cygpath -w` when it exists, and `--path` is honoured (the task then starts the poller through `powershell -EncodedCommand` with that PATH; without `--path` the task keeps the system PATH). The poller enforces a
single instance per host, and logs to `~/Library/Logs/relay-poll.log` (macOS) or the journal (Linux).

## Attest (optional, signed)

Config `attest_cmd` (argv, `{python}` and `$VAR` expand like `undeliverable_cmd`) and `attest_timeout_s` (default 10), plus optional `attest_prefix` (string, default `[relay-attest] `)
let a host vouch for a message. `relay send` runs the command as a child; one JSON object on stdout
(`sid, uuid, ts, text, prev`) is stored in the envelope field `attest` with the sender's own host name. Nothing
a caller types can set it (`--attest` is refused), a failing command never blocks a send, and unset means no
field at all. A non-string or empty `attest_prefix` is a `relay: bad config` exit 1.

**Signing.** An attest is shown only if it is signed (HMAC-SHA256) with a key the receiving host also holds.
Config `attest_key_file` is a path to a local key file (mode 600, at least 16 bytes; a file that is missing, readable by
group/others, or too short is a `relay: bad config` exit 1 on send), and `attest_keys` is an optional
`{"host": "keyfile"}` map of per-sender-host verification keys (an entry wins over `attest_key_file`);
`attest_max_age_s` (default 600) is how old a signature may be on arrival. Generate a key with
`head -c 32 /dev/urandom | base64 > key; chmod 600 key`. **Keep the key out of the bucket credentials and the bucket**, and copy it
out of band (not through relay) to the hosts that should trust each other.

`relay send` signs, per destination, a canonical JSON of `{v, host, ts, text, prev, sid, uuid, message id, to, target host,
signed_at}`, so a signed attest cannot be moved to another message, recipient or target host. A sender with no key sends
no attest (and says so). On the receiving host the poller verifies the signature, the age (`signed_at` within
`attest_max_age_s`, not more than 5 min in the future) and that this message id was never accepted before (a seen-list in
the state dir). Only then is the attest copied into the spool record, with `"sig_ok": true` and `"signer"`; the bridge
re-verifies and writes the one header line in front of the relay header (bridge path only; the courier path adds nothing):
`[relay-attest] {"v":1,"host":..,"at":..,"text":..,"prev":..,"sid":..,"uuid":..,"sig_ok":true,"signer":..}`.
Anything else (unsigned, wrong key, tampered, wrong target, stale, replayed, receiver without a key, key unusable) is
**dropped entirely**: the line is never shown, the message body is still delivered, and `relay.log` (or the bridge log) records why. Spool
and done records carry `sig_ok` (false when an attest arrived and was dropped; no `attest` is kept then), so a verifier can
require `sig_ok == true`. The read-receipt matcher skips the configured prefix and also the legacy `[sean-typed-remote] `.

Trust model, plainly. The signature proves that a holder of the key produced this attest for this message; it does not
prove who typed what (the sender's `attest_cmd` decides that) and it is only as good as the key. Anyone with the key
(on any host that has it) can mint a valid attest naming any host: with one shared `attest_key_file`, `signer` is just the
host name the key-holder claimed; use a per-host `attest_keys` map (each sender its own key, each receiver holding only the
keys of senders it trusts) to make `signer` mean something. Bucket write access alone no longer forges an attest; bucket write plus
the key does. A message that waits in the queue longer than `attest_max_age_s` (e.g. an offline host) arrives without its
attest, and a redelivery of the same message id never gets it twice; raise `attest_max_age_s` if that matters more
than the replay window. Clocks must agree to within the max age. The message text itself is not signed or encrypted.

## Tests

```
tests/run.sh                      # offline: fake curl, directory store, fake courier; no credentials
FILESHARE_LIVE=1 tests/run.sh     # also a live round trip against the bucket in your env file
```

## License

MIT.

## Delivery trust

- **Courier success** needs the courier's exit code 0 and, on stdout only, a JSON line with `"success": true`, a well-formed `msg_id` and a
  recipient (`to` / `recipient` / `target`, also under `routing`) equal to the intended session; a result that echoes the message must carry
  this relay id. Success-shaped text anywhere else (stderr, prose, the message itself) is a failure and the message goes to the fallback. The
  message text is passed in a block between two lines carrying a random per-call token, so the text cannot end the block or redirect the courier.
- **`relay reply`** reads the sender's address from a bucket receipt or a received envelope, both untrusted. It sends only to exactly one host
  and one session id (hex id or `codex[:label]`); anything else is refused and nothing is sent.
- **Urgent pages** clear on a `read` receipt event only when it was written by the target host's own poller (`by_host` on the event equals the
  marker's host) and the receipt's `id` field equals the marker's id. A bare `status: read`, or a read from another host, does not stop the
  ladder; `relay ack` (the operator) still does. Receipts written before `by_host` existed no longer clear a page. A transcript read is matched
  only on the id in the header's tail position (`..., id <ID>[, reply-to h/s]]`) and is scanned from the transcript size at hand-off, so an
  earlier turn cannot count. Residual: anyone who can write to the bucket can still set an urgent marker's `acked` field; the bucket is a trust boundary.
