#!/usr/bin/env bash
# relay-install-service rendering: parse the rendered output with real parsers (systemd quoting rules,
# plistlib + plutil, PowerShell literal rules) instead of grepping text. Paths hold spaces, quotes, & < > % $.
. "$(dirname "$0")/lib/scrub-env.sh"
here="$(cd "$(dirname "$0")/.." && pwd)"
PY="$(command -v python3)"
"$PY" -I "$here/tests/lib/svc_render_check.py" "$here"
exit $?
