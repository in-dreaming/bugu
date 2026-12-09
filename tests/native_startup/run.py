"""Focused diagnostics regression. Explicit tool/cache/output paths; no downloads."""
import argparse, hashlib, json, os, pathlib, subprocess
p=argparse.ArgumentParser()
p.add_argument('--zig',required=True);p.add_argument('--global-cache',required=True)
p.add_argument('--output',required=True);a=p.parse_args()
r=pathlib.Path(__file__).resolve().parents[2];out=pathlib.Path(a.output).resolve();out.mkdir(parents=True,exist_ok=True)
t=r/'tests/native_startup';g=r/'third_party_adapters/gpu';env=dict(os.environ,ZIG_GLOBAL_CACHE_DIR=str(pathlib.Path(a.global_cache).resolve()))
paths=[g/'startup_diagnostics.zig',g/'gpu_adapter.zig',r/'tools/sme_authoring/app/gpu_host.zig',r/'tools/sme_ui/gpu_renderer.zig',r/'tools/sme_authoring/app/main.zig',*sorted(t.glob('*.zig'))]
def guard():return {str(x.relative_to(r)):hashlib.sha256(x.read_bytes()).hexdigest() for x in paths}
before=guard();(out/'source-before.json').write_text(json.dumps(before,indent=2)+'\n')
results=[]
for mode in ['Debug','ReleaseSafe']:
    base=[a.zig,'version']
    commands=[['test',str(g/'startup_diagnostics.zig'),'-O',mode,'--cache-dir',str(out/'cache')]]
    binary=out/('host-'+mode+('.exe' if os.name=='nt' else ''))
    commands += [['build-exe','-O',mode,'-femit-bin='+str(binary),'--cache-dir',str(out/'cache'),
        '--dep','gpu_adapter','--dep','host','-Mroot='+str(t/'host_test.zig'),
        '--dep','diagnostic','-Mgpu_adapter='+str(t/'gpu_mock.zig'),
        '--dep','gpu_adapter','--dep','sme-ui','--dep','sme-ui-renderer','--dep','sme-ui-platform','--dep','sme-author-app',
        '-Mhost='+str(r/'tools/sme_authoring/app/gpu_host.zig'),
        '-Mdiagnostic='+str(g/'startup_diagnostics.zig'),'--dep','gpu_adapter','-Msme-ui-renderer='+str(t/'renderer_mock.zig'),
        '-Msme-ui='+str(t/'unused.zig'),'-Msme-ui-platform='+str(t/'unused_platform.zig'),'-Msme-author-app='+str(t/'unused_app.zig')]]
    for n,args in enumerate(commands):
        cmd=[a.zig,*args];v=subprocess.run(cmd,env=env,capture_output=True)
        (out/f'{mode}-{n}.log').write_bytes(v.stdout+v.stderr)
        results.append({'command':cmd,'exit':v.returncode})
        if v.returncode:break
    else:
        v=subprocess.run([str(binary)],env=env,capture_output=True)
        (out/f'{mode}-host.log').write_bytes(v.stdout+v.stderr)
        results.append({'command':[str(binary)],'exit':v.returncode})
    if results[-1]['exit']:break
after=guard();(out/'source-after.json').write_text(json.dumps(after,indent=2)+'\n')
(out/'results.json').write_text(json.dumps({'zig':subprocess.check_output(base,env=env).decode().strip(),'results':results,'guard_equal':before==after},indent=2)+'\n')
raise SystemExit(0 if before==after and all(x['exit']==0 for x in results) else 1)
