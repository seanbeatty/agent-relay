# helpers for tests/test-install-service.sh: parse rendered service output (stdlib only)
import sys, re, json, plistlib

def systemd_split(s):
    """systemd's quoting for one ExecStart/Environment value: split into words honouring "..." '...' and backslash."""
    out, cur, q, i, have = [], [], None, 0, False
    while i < len(s):
        c = s[i]
        if c == '\\' and i + 1 < len(s) and q != "'":
            n = s[i + 1]; cur.append({'n': '\n', 't': '\t'}.get(n, n)); i += 2; have = True; continue
        if q:
            if c == q: q = None
            else: cur.append(c)
        elif c in '"\'': q = c; have = True
        elif c in ' \t':
            if have: out.append(''.join(cur)); cur, have = [], False
        else: cur.append(c); have = True
        i += 1
    if q: raise SystemExit('unterminated quote')
    if have: out.append(''.join(cur))
    return out

def sd_unspec(w):  # %% -> %, $$ -> $
    return w.replace('%%', '%').replace('$$', '$')

def ps_literals(text):
    """every single-quoted PowerShell literal, in order, with '' unescaped"""
    return [m.replace("''", "'") for m in re.findall(r"'((?:[^']|'')*)'", text)]

if __name__ == '__main__':
    kind, path = sys.argv[1], sys.argv[2]
    text = open(path, encoding='utf-8').read()
    if kind == 'systemd':
        res = {}
        for ln in text.splitlines():
            if ln.startswith('ExecStart='):
                res['exec'] = [sd_unspec(w) for w in systemd_split(ln[len('ExecStart='):])]
            elif ln.startswith('Environment='):
                res['env'] = [sd_unspec(w) for w in systemd_split(ln[len('Environment='):])]
            elif ln.startswith('WorkingDirectory='):
                res['wd'] = ln[len('WorkingDirectory='):].replace('%%', '%')
        print(json.dumps(res))
    elif kind == 'plist':
        d = plistlib.loads(open(path, 'rb').read())
        print(json.dumps({'args': d['ProgramArguments'], 'env': d['EnvironmentVariables'], 'wd': d['WorkingDirectory'], 'label': d['Label']}))
    elif kind == 'ps1':
        res = {}
        for ln in text.splitlines():
            m = re.match(r"^\$(py|relay|home_|svcPath)\s*=\s*(.*)$", ln)
            if m: res[m.group(1)] = ps_literals(m.group(2))[0]
            m = re.match(r"^\$usePath\s*=\s*(\d)", ln)
            if m: res['usePath'] = int(m.group(1))
        res['register_label'] = [ps_literals(l)[0] for l in text.splitlines() if l.startswith('Register-ScheduledTask')][0]
        print(json.dumps(res))
