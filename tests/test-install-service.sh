#!/usr/bin/env bash
# relay-install-service: offline. HOME is a temp dir; no launchctl/systemctl is ever run.
. "$(dirname "$0")/lib/scrub-env.sh"
here="$(cd "$(dirname "$0")/.." && pwd)"
svc="$here/bin/relay-install-service"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home weird&dir"; mkdir -p "$HOME"
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }
chk() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

for os in macos linux windows; do
  out="$(bash "$svc" --dry-run --os $os 2>&1)"; rc=$?
  chk "$os dry-run exits 0" '[ $rc = 0 ]'
  chk "$os dry-run no placeholder" '! printf "%s" "$out" | grep -q "@[A-Z_]*@"'
  chk "$os dry-run mentions relay poll" 'printf "%s" "$out" | grep -q "relay.*poll"'
  case "$os" in macos) f="$HOME/Library/LaunchAgents/relay-poll.plist";;
    linux) f="$HOME/.config/systemd/user/relay-poll.service";; windows) f="$HOME/.relay/relay-poll-task.ps1";; esac
  chk "$os dry-run writes nothing" '[ ! -e "$f" ]'
  out="$(bash "$svc" --os $os 2>&1)"; rc=$?
  chk "$os real write exits 0" '[ $rc = 0 ]'
  chk "$os file written" '[ -f "$f" ]'
  chk "$os no placeholder in file" '! grep -q "@[A-Z_]*@" "$f"'
  chk "$os names no live launchctl run" 'printf "%s" "$out" | grep -q "not loaded"'
  case "$os" in
    macos)
      chk "plist KeepAlive+RunAtLoad" 'grep -q KeepAlive "$f" && grep -q RunAtLoad "$f"'
      chk "plist poll arg" 'grep -q "<string>poll</string>" "$f"'
      chk "plist log path" 'grep -q "Library/Logs/relay-poll.log" "$f"'
      if command -v plutil >/dev/null 2>&1; then chk "plutil -lint" 'plutil -lint "$f" >/dev/null'; fi;;
    linux)
      chk "unit ExecStart relay poll" 'grep -Eq "^ExecStart=\".*\" \".*/relay\" poll$" "$f"'
      chk "unit Restart=always" 'grep -q "^Restart=always" "$f"';;
    windows)
      chk "ps1 AtLogOn + restart" 'grep -q AtLogOn "$f" && grep -q RestartCount "$f"';;
  esac
  bash "$svc" --uninstall --os $os >/dev/null 2>&1
  chk "$os uninstall removes" '[ ! -e "$f" ]'
done
chk "bad option rejected" '! bash "$svc" --bogus >/dev/null 2>&1'
[ $fail = 0 ] && echo "ALL PASS" || echo "FAILED"
exit $fail
