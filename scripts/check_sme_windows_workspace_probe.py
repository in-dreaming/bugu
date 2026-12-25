#!/usr/bin/env python3
"""Actual private workspace scan preflight gate, independent of Graph build."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser();p.add_argument("--zig",default="zig")
    p.add_argument("--optimize",choices=["O0","O2"],required=True);p.add_argument("--work-dir",type=Path,required=True)
    a=p.parse_args()
    work=a.work_dir.resolve();work.mkdir()
    exe=work/"probe supervisor.exe"
    cmd=[a.zig,"cc","-target","x86_64-windows-gnu","-std=c11","-municode","-Wall","-Wextra","-Werror","-"+a.optimize,"-DBUGU_PRIVATE_SUPERVISOR_V1",str(ROOT/"tools/sme_common/windows_supervisor.c"),str(ROOT/"tools/sme_common/windows_private_workspace.c"),str(ROOT/"tools/sme_common/windows_private_fs.c"),"-lbcrypt","-ladvapi32","-lntdll","-o",str(exe)]
    print(cmd,flush=True);subprocess.run(cmd,check=True,timeout=240)
    sha=hashlib.sha256(exe.read_bytes()).hexdigest()
    def run(args):
        r=subprocess.run([str(exe),"--self-sha",sha,*args],cwd=work,capture_output=True,timeout=20)
        print(json.dumps({"argv":args,"exit":r.returncode,"stdout":r.stdout.decode("utf-8"),"stderr":r.stderr.decode("utf-8")}),flush=True)
        return r
    root=work/"private workspace";r=run(["--provision-root",str(root)])
    assert r.returncode==0;rid=json.loads(r.stdout)["identity"]
    r=run(["--probe-workspace",str(root),rid,"268435456"])
    assert r.returncode==0, "empty private root scan rejected"
    r=run(["--provision-child",str(root),rid,"ordinary"])
    assert r.returncode==0
    r=run(["--probe-workspace",str(root),rid,"268435456"])
    assert r.returncode==0, "actual private child scan rejected"
    print(json.dumps({"status":"PASS","cases":2}))
if __name__=="__main__":main()
