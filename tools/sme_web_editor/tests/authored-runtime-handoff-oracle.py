"""Independent decoder/PCM check for two downloaded and relocated authored handoffs.
Never publishes, changes media or runs a live/device host. Two reference/oracle pairs.
"""
import argparse, hashlib, json, os, pathlib, subprocess, sys
P = pathlib.Path
DEBUG = P(__file__).resolve().parents[2] / 'sme_debug'
sys.dont_write_bytecode = True
sys.path.insert(0, str(DEBUG))
from authored_timing_reference_v1 import AuthoredTiming
def digest(p): return hashlib.sha256(P(p).read_bytes()).hexdigest()
def put(p, x):
    with p.open('x', encoding='utf-8') as f: json.dump(x, f, indent=2); f.write('\n')
def main():
    p=argparse.ArgumentParser()
    for name in ('http-root','reference','reference-sha256','expected-route','output'): p.add_argument('--'+name, required=True)
    a=p.parse_args(); root=P(a.http_root).resolve(); out=P(a.output).resolve(); out.mkdir()
    cases=json.loads((root/'cases.json').read_text()); result=json.loads((root/'RESULT.json').read_text())
    assert len(cases)==2 and result['serverClosed'] and result['authorPathsDetached'] and result['missingSidecarRejected']
    assert digest(a.reference)==a.reference_sha256
    route=json.loads(P(a.expected_route).read_text()); assert len(route)==3 and route[0]==route[2] and route[0]!=route[1]
    reports=[]
    for case in cases:
        work=out/case['name']; work.mkdir()
        bundle=P(case['relocated'])/'bundle'; raw=P(case['sourceProject']); render=P(case['output'])
        assert digest(render/'output.wav')==case['manifest']['preview']['sha256']
        assert digest(bundle/'project.toml')==digest(raw/'project.toml')==case['manifest']['project']['sourceSha256']
        source=AuthoredTiming((raw/'project.toml').read_bytes()); expected=work/'expected-timing.json'; put(expected,source.expectation())
        expected_route=work/'expected-route.json'; put(expected_route,route)
        dsp=json.loads((bundle/'sidechain.json').read_text())
        ref=work/'reference'; oracle=work/'oracle.json'
        commands=[('reference',[a.reference,'--bank',str(bundle/'bank.smebank'),'--expected-timing',str(expected),'--output-dir',str(ref)]),
                  ('oracle',[sys.executable,'-B',str(DEBUG/'authored_scene_pcm_oracle_v1.py'),'--bundle',str(bundle),'--project',str(raw),'--render',str(render),'--reference',str(ref),'--expected-timing',str(expected),'--expected-route',str(expected_route),'--expect-enabled',str(dsp['sidechain_enabled']).lower(),'--expect-gain-db',str(dsp['music_gain_db']),'--report',str(oracle)])]
        for name,argv in commands:
            with (work/(name+'.stdout.log')).open('xb') as stdout,(work/(name+'.stderr.log')).open('xb') as stderr:
                proc=subprocess.run(argv,cwd=work,stdout=stdout,stderr=stderr,timeout=180,check=False)
            assert proc.returncode==0, (name,proc.returncode)
        report=json.loads(oracle.read_text());assert report['result']=='passed';reports.append({'name':case['name'],'oracle':report})
    assert digest(a.reference)==a.reference_sha256
    put(out/'RESULT.json',{'success':True,'cases':reports,'shippingQualified':False,'physicalDeviceQualified':False})
if __name__=='__main__':
    assert os.environ.get('BUGU_AUTHORED_HANDOFF_APPROVED')=='one-project-two-saved-exports'
    main()
