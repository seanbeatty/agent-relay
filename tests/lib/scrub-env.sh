# Sourced at the top of every tests/test-*.sh: drop inherited session/relay env so a suite
# behaves the same inside a live Claude/Codex session as in a bare shell. Each test then sets
# only what it needs. bash 3.2-safe (compgen -e, no sed alternation).
for _v in $(compgen -e); do
  case "$_v" in CLAUDE_*|RELAY_*|CODEX_*) unset "$_v";; esac
done
unset _v
