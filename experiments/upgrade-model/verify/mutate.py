#!/usr/bin/env python3
"""mutate.py NAME VARIANT OLD NEW [OLD NEW ...] [--set KEY=VALUE ...] [--inv "INVS"] [--to SECONDS]
Copies ../Upgrade.tla into NAME/, applies each exact replacement (each OLD must occur once),
takes ../MC_VARIANT.cfg (optionally overriding constants or invariants), runs TLC -workers 1."""
import sys, os, re, subprocess, shutil
a = sys.argv[1:]
name, variant = a[0], a[1]; rest = a[2:]
sets, inv, to, pairs = [], None, 300, []
i = 0
while i < len(rest):
    if rest[i] == '--set': sets.append(rest[i+1]); i += 2
    elif rest[i] == '--inv': inv = rest[i+1]; i += 2
    elif rest[i] == '--to': to = int(rest[i+1]); i += 2
    else: pairs.append((rest[i], rest[i+1])); i += 2
here = os.path.dirname(os.path.abspath(__file__))
d = os.path.join(here, name); os.makedirs(d, exist_ok=True)
src = open(os.path.join(here, '..', 'Upgrade.tla')).read()
for old, new in pairs:
    c = src.count(old)
    if c != 1: sys.exit(f"{name}: '{old[:60]}' occurs {c} times")
    src = src.replace(old, new)
open(os.path.join(d, 'Upgrade.tla'), 'w').write(src)
cfg = open(os.path.join(here, '..', f'MC_{variant}.cfg')).read()
for kv in sets:
    k, v = kv.split('=', 1)
    cfg, nsub = re.subn(rf'^  {k} = .*$', f'  {k} = {v}', cfg, flags=re.M)
    if nsub != 1: sys.exit(f"no constant {k}")
if inv is not None:
    cfg = re.sub(r'^INVARIANTS .*$', f'INVARIANTS {inv}', cfg, flags=re.M)
open(os.path.join(d, 'MC.cfg'), 'w').write(cfg)
jar = os.path.join(here, '..', '..', '..', 'fencing-model', 'tools', 'tla2tools.jar')
log = os.path.join(d, 'tlc.log')
with open(log, 'w') as f:
    try:
        rc = subprocess.run(['java', '-XX:+UseParallelGC', '-Xmx3g', '-cp', jar, 'tlc2.TLC', '-workers', '1',
                             '-deadlock', '-noGenerateSpecTE', '-config', 'MC.cfg', '-metadir', 'states',
                             '-dumpTrace', 'json', 'trace.json', 'Upgrade.tla'],
                            cwd=d, stdout=f, stderr=subprocess.STDOUT, timeout=to).returncode
    except subprocess.TimeoutExpired:
        rc = 'timeout'
shutil.rmtree(os.path.join(d, 'states'), ignore_errors=True)
t = open(log).read()
res = re.findall(r'Invariant \w+ is violated|Temporal property \w+ was violated|No error has been found|Error: .*', t)
ds = re.findall(r'(\d+) distinct states found', t)
dp = re.findall(r'depth of the complete state graph search is (\d+)', t)
print(f"{name:28s} on {variant:16s} rc={rc}  {res[0] if res else '?':40s} states={ds[-1] if ds else '?'} depth={dp[-1] if dp else '?'}")
