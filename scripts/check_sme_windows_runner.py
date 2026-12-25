#!/usr/bin/env python3
"""Actual private production runChild backend on native Windows."""
import argparse
from pathlib import Path
import platform
import subprocess

ROOT=Path(__file__).resolve().parents[1]

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--zig",required=True);p.add_argument("--node",required=True)
    p.add_argument("--optimize",choices=["Debug","ReleaseSafe"],required=True)
    p.add_argument("--bin-dir",type=Path,required=True)
    p.add_argument("--build-dir",type=Path,required=True)
    p.add_argument("--host-dir",type=Path,required=True)
    p.add_argument("--work-dir",type=Path,required=True)
    a=p.parse_args();assert platform.system()=="Windows" and platform.machine().lower() in ("amd64","x86_64")
    work=a.work_dir.resolve();work.mkdir()
    supervisor=work/"private supervisor 验收.exe";worker=work/"test worker 见证.exe"
    common=[a.zig,"cc","-target","x86_64-windows-gnu","-std=c11","-municode","-Wall","-Wextra","-Werror","-O0" if a.optimize=="Debug" else "-O2"]
    cmd=common+["-DBUGU_PRIVATE_SUPERVISOR_V1",str(ROOT/"tools/sme_common/windows_supervisor.c"),str(ROOT/"tools/sme_common/windows_private_workspace.c"),str(ROOT/"tools/sme_common/windows_private_fs.c"),"-lbcrypt","-ladvapi32","-lntdll","-o",str(supervisor)]
    print(cmd,flush=True);subprocess.run(cmd,check=True,timeout=360)
    cmd=common+[str(ROOT/"tests/sme/windows/supervisor_worker.c"),"-o",str(worker)]
    print(cmd,flush=True);subprocess.run(cmd,check=True,timeout=360)
    subprocess.run([a.node,str(ROOT/"scripts/check_sme_windows_runner.mjs"),str(supervisor),str(worker),str(a.bin_dir.resolve()),str(a.build_dir.resolve()),str(a.host_dir.resolve()),str(work/"actual cases")],check=True,timeout=360)
if __name__=="__main__":main()
