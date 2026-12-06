import os, sys, json, re, subprocess, tempfile, shutil, plistlib
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import svc_parse as P

here = sys.argv[1]
svc = os.path.join(here, 'bin', 'relay-install-service')
relay = os.path.join(here, 'bin', 'relay')
T = tempfile.mkdtemp()
fails = []

def chk(name, cond):
    print(('ok   ' if cond else 'FAIL ') + name)
    if not cond: fails.append(name)

HOME = os.path.join(T, "ho me", "o'br&<x>%h\\$USER")
os.makedirs(HOME)
FAKEPY = os.path.join(T, "py dir", "it's \"py\"", "python3")
SPATH = "/opt/a b:/opt/it's:/x%y:/z$w"

def run(*args, env=None, script=svc, cwd=None, keep_comments=False):
    e = {'PATH': os.environ['PATH'], 'HOME': HOME}
    e.update(env or {})
    r = subprocess.run(['bash', script, '--dry-run'] + list(args), env=e, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    if keep_comments: return r.stdout
    return '\n'.join(l for l in r.stdout.splitlines() if not l.startswith('#')) + '\n'

# ---- systemd
out = run('--os', 'linux', '--python', FAKEPY, '--path', SPATH)
exec_l = [l for l in out.splitlines() if l.startswith('ExecStart=')][0]
words = [P.sd_unspec(w) for w in P.systemd_split(exec_l[len('ExecStart='):])]
chk('systemd ExecStart is exactly python, relay, poll', words == [FAKEPY, relay, 'poll'])
env_l = [l for l in out.splitlines() if l.startswith('Environment=')][0]
chk('systemd Environment PATH round-trips (% and $ escaped)', [P.sd_unspec(w) for w in P.systemd_split(env_l[12:])] == ['PATH=' + SPATH])
wd = [l for l in out.splitlines() if l.startswith('WorkingDirectory=')][0][17:]
chk('systemd WorkingDirectory round-trips', wd.replace('%%', '%') == HOME)
if shutil.which('systemd-analyze'):
    d = os.path.join(T, 'unit'); os.makedirs(d)
    # verify wants an existing absolute executable
    fp = os.path.join(d, 'relay-poll.service'); open(fp, 'w').write(out)
    r = subprocess.run(['systemd-analyze', 'verify', fp], capture_output=True, text=True)
    chk('systemd-analyze verify has no syntax complaint', 'Invalid' not in r.stderr and 'quot' not in r.stderr.lower())
# checkout path with a space (Codex 13)
co = os.path.join(T, 'check out'); os.makedirs(co + '/bin')
shutil.copy(svc, co + '/bin'); shutil.copy(relay, co + '/bin'); shutil.copytree(os.path.join(here, 'contrib'), co + '/contrib')
out = run('--os', 'linux', script=co + '/bin/relay-install-service')
l = [x for x in out.splitlines() if x.startswith('ExecStart=')][0]
w = P.systemd_split(l[10:])
chk('systemd checkout path with a space stays one argument', len(w) == 3 and w[1] == co + '/bin/relay')

# ---- launchd
out = run('--os', 'macos', '--python', FAKEPY, '--path', SPATH)
pl = os.path.join(T, 'p.plist'); open(pl, 'w').write(out)
d = plistlib.loads(out.encode())
chk('plist program args intact', d['ProgramArguments'] == [FAKEPY, relay, 'poll'])
chk('plist PATH, HOME, WorkingDirectory round-trip', d['EnvironmentVariables']['PATH'] == SPATH and d['EnvironmentVariables']['HOME'] == HOME and d['WorkingDirectory'] == HOME)
if shutil.which('plutil'):
    chk('plutil -lint on hostile paths', subprocess.run(['plutil', '-lint', pl], capture_output=True).returncode == 0)

# ---- PowerShell
def ps(*args, env=None):
    out = run('--os', 'windows', *args, env=env)
    res = {}
    for ln in out.splitlines():
        m = re.match(r"^\$(py|relay|home_|svcPath)\s*=\s*(.*)$", ln)
        if m: res[m.group(1)] = P.ps_literals(m.group(2))[0]
        m = re.match(r"^\$usePath\s*=\s*(\d)", ln)
        if m: res['usePath'] = int(m.group(1))
    res['task'] = [P.ps_literals(l)[0] for l in out.splitlines() if l.startswith('Register-ScheduledTask')][0]
    res['text'] = out
    return res

r = ps('--python', FAKEPY)
full = run('--os', 'windows', keep_comments=True)
chk('ps1 python path with quotes round-trips', r['py'] == FAKEPY)
chk('ps1 home with apostrophe round-trips', r['home_'] == HOME)
chk('ps1 no --path: PATH not overridden', r['usePath'] == 0 and r['svcPath'] == '')
chk('ps1 comment uses the real cmdlet name Unregister-ScheduledTask', 'Unregister-ScheduledTask -TaskName' in full and 'Unregister-Scheduled-Task' not in full)
fb = os.path.join(T, 'fakebin'); os.makedirs(fb)
open(fb + '/cygpath', 'w').write("""#!/bin/sh
conv() { printf 'C:%s' "$(printf '%s' "$1" | tr / '\\\\')"; }
case "$1" in
  -w) conv "$2";;
  -wp) printf '%s' "$2" | tr ':' '\\n' | while IFS= read -r e || [ -n "$e" ]; do printf '%s;' "$(conv "$e")"; done | sed 's/;$//';;
esac
""")
os.chmod(fb + '/cygpath', 0o755)
cyg = {'PATH': fb + ':' + os.environ['PATH']}
r = ps('--python', FAKEPY, '--path', '/opt/a b:/c', env=cyg)
chk('ps1 converts python and relay paths with cygpath -w', r['py'].startswith('C:\\') and r['relay'].startswith('C:\\') and r['relay'].endswith('\\relay') and '/' not in r['relay'])
chk('ps1 honours --path (cygpath -wp list, usePath=1)', r['svcPath'] == 'C:\\opt\\a b;C:\\c' and r['usePath'] == 1)
r = ps('--python', FAKEPY, '--path', "C:\\it's;D:\\x")
chk('ps1 --path with apostrophe round-trips', r['svcPath'] == "C:\\it's;D:\\x" and r['usePath'] == 1)
r = ps('--python', FAKEPY, '--label', "it's")
chk('ps1 label with apostrophe is escaped', r['task'] == "it's")
out = subprocess.run(['bash', svc, '--dry-run', '--os', 'windows', '--label', "it's"], env={'PATH': os.environ['PATH'], 'HOME': HOME}, capture_output=True, text=True).stdout
chk('windows load/unload command escapes the label', "TaskName 'it''s'" in out)

shutil.rmtree(T, ignore_errors=True)
print('ALL PASS' if not fails else 'FAILED')
sys.exit(1 if fails else 0)
