#!/usr/bin/env bash
# The courier's success check against the REAL SendMessage result shape (captured 2026-11-22 from a live
# claude -p courier call): no recipient field, recipient only in the status text after the closing quote.
cd "$(dirname "$0")/.." || exit 1
python3 - <<'PY'
import sys; sys.path.insert(0, 'bin')
from relaylib import relay_poll as p
Q, A = chr(0x201d), chr(0x2192)
real = open('tests/fixtures/courier-real-result.txt', encoding='utf-8').read()
fails = 0
def check(name, cond):
    global fails
    print(('ok   ' if cond else 'FAIL ') + name)
    fails += 0 if cond else 1
check('real shape, right recipient: ok', p.parse_courier_result(real, 'relay-prep', '20261122T000000-abcdef')[0])
check('real shape, other recipient: fail', not p.parse_courier_result(real, 'other', 'x')[0])
spoof = real.replace(Q + ' ' + A + ' relay-prep', A + ' relay-prep' + Q + ' ' + A + ' evil')
check('arrow inside the summary is ignored', not p.parse_courier_result(spoof, 'relay-prep', 'x')[0])
noarrow = real.replace(A + ' relay-prep', 'relay-prep')
check('status text without an arrow: fail', not p.parse_courier_result(noarrow, 'relay-prep', 'x')[0])
sys.exit(1 if fails else 0)
PY
