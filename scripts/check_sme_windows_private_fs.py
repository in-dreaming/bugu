#!/usr/bin/env python3
"""Actual local NTFS private filesystem/held-handle publication gate.

Native Windows only, synthetic fresh fixture paths, no production write gate.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
EXPECTED=["private-create-owner-dacl","held-parent-denies-delete-open","staged-payload-and-nested-policy-bytes","same-volume-payload-identity-private-atomic-visibility","no-clobber-existing-identity-and-bytes","no-clobber-file-destination","wrong-payload-id-rejected-before-rename","invalid-components-traversal-ads-device","wider-dacl-rejected","owner-mismatch-rejected","directory-reparse-rejected","dangling-link-no-create-through","file-reparse-wrong-type-rejected","hardlink-alias-rejected"]
PAYLOAD=bytes([0,1,2,0xff,0x7f,0x80,0x41,0,0x7a,0x9e,0x5a])
OLD=bytes([0x51,0,0x52,0xff])

def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--zig',default='zig');p.add_argument('--optimize',choices=['O0','O2'],required=True);p.add_argument('--work-dir',type=Path,required=True);a=p.parse_args()
    if platform.system()!='Windows' or platform.machine().lower() not in ('amd64','x86_64'):p.error('native Windows x64 required')
    work=a.work_dir.resolve();work.mkdir(parents=True,exist_ok=False);exe=work/'private fs 验收.exe';parent=work/'trusted parent 中文';parent.mkdir()
    module=ROOT/'tools/sme_common/windows_private_fs.c';header=module.with_suffix('.h');probe=ROOT/'tests/sme/windows/private_fs_probe.c'
    cmd=[a.zig,'cc','-target','x86_64-windows-gnu','-std=c11','-municode','-Wall','-Wextra','-Werror','-'+a.optimize,'-I',str(module.parent),str(module),str(probe),'-ladvapi32','-lntdll','-o',str(exe)]
    build=subprocess.run(cmd,capture_output=True,timeout=360,check=False);(work/'build.stdout.log').write_bytes(build.stdout);(work/'build.stderr.log').write_bytes(build.stderr);print(build.stdout.decode(errors='replace'),end='',flush=True);print(build.stderr.decode(errors='replace'),end='',flush=True)
    if build.returncode:raise SystemExit(build.returncode)
    run=subprocess.run([str(exe),str(parent)],cwd=work,shell=False,capture_output=True,timeout=120,check=False);(work/'probe.stdout.log').write_bytes(run.stdout);(work/'probe.stderr.log').write_bytes(run.stderr);print(run.stdout.decode(errors='replace'),end='',flush=True);print(run.stderr.decode(errors='replace'),end='',flush=True)
    stdout=run.stdout.decode('ascii',errors='strict').replace('\r\n','\n');observed=[line.split()[1] for line in stdout.splitlines() if line.startswith('PASS ')];ids={m[0]:(m[1],m[2],m[3]) for m in re.findall(r'^ID ([\w-]+) volume=([0-9a-f]{16}) file=([0-9a-f]{32}) links=(\d+)$',stdout,re.M)}
    record=dict(platform=platform.platform(),optimize=a.optimize,source_sha256={'module':sha(module),'header':sha(header),'probe':sha(probe)},binary_sha256=sha(exe),argv=cmd,exit_code=run.returncode,observed=observed,expected=EXPECTED,identities=ids,stdout_sha256=hashlib.sha256(run.stdout).hexdigest(),stderr_sha256=hashlib.sha256(run.stderr).hexdigest())
    (work/'result.json').write_text(json.dumps(record,indent=2),encoding='utf-8');print(json.dumps(record),flush=True)
    if run.returncode or run.stderr or observed!=EXPECTED:raise SystemExit(1)
    for l,r in [('payload-before','payload-final'),('nested-before','nested-final'),('file-before','file-final'),('outer-before','outer-after'),('existing-before','existing-after'),('existing-file-before','existing-file-after'),('existing-leaf-file-before','existing-leaf-file-after')]:assert ids[l]==ids[r],(l,r)
    assert ids['payload-final']!=ids['outer-before'] and ids['payload-final'][0]==ids['outer-before'][0]
    root=parent/'private fixture';final=root/'published';assert sorted(x.name for x in final.iterdir())==['nested'];assert sorted(x.name for x in (final/'nested').iterdir())==['bytes.bin'];assert (final/'nested/bytes.bin').read_bytes()==PAYLOAD
    assert sorted(x.name for x in (root/'existing').iterdir())==['old.bin'] and (root/'existing/old.bin').read_bytes()==OLD and (root/'existing-file.bin').read_bytes()==OLD
    assert (root/'staging container/payload-second/new.bin').read_bytes()==PAYLOAD and not (root/'staging container/payload').exists()
    assert not (root/'identity-mismatch').exists() and not (root/'weak/must-not-create').exists() and not (root/'must-not-create').exists()
    for name in ['linked directory','dangling directory','linked file']:assert (root/name).is_symlink()
    assert (root/'ordinary.bin').read_bytes()==(root/'hard alias.bin').read_bytes()==PAYLOAD and os.stat(root/'ordinary.bin').st_nlink==2
    assert re.search(r'OBSERVE absent=[1-9]\d* present=[1-9]\d* exact_bytes=11',stdout)
    print(json.dumps({'status':'PASS','cases':len(observed),'exact_payload_hex':PAYLOAD.hex(),'exact_existing_hex':OLD.hex(),'same_payload_identity':True,'same_nested_and_file_identity':True,'existing_identity_unchanged':True,'independent_inventory_bytes':True}),flush=True)

if __name__=='__main__':main()
