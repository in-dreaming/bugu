#!/usr/bin/env python3
"""Frozen 4-case / 16-process authored timing qualification, first failure stops.
CONFIG FRESH_ROOT. Fixture generation is a separately authorized prior stage.
"""
import hashlib,json,os,pathlib,signal,subprocess,sys,time,tomllib
from authored_timing_reference_v1 import AuthoredTiming,require
P=pathlib.Path

def sha(data):return hashlib.sha256(data).hexdigest()
def put(path,value):path.write_text(json.dumps(value,indent=2)+'\n')
def tree(root):
    require(not root.is_symlink() and not any(p.is_symlink() for p in root.rglob('*')),'no symlinks')
    return {str(p.relative_to(root)):sha(p.read_bytes()) for p in sorted(root.rglob('*')) if p.is_file()}
def absent(pid):
    try:os.kill(pid,0);return False
    except ProcessLookupError:return True

def main():
    require(os.environ.get('BUGU_AUTHORED_SCENE_APPROVED')=='four-cases-sixteen-processes-no-retry','explicit execution approval')
    require(len(sys.argv)==3,'CONFIG NEW_ROOT')
    c=json.loads(P(sys.argv[1]).read_text());root=P(sys.argv[2]).resolve();root.mkdir(mode=0o700)
    source=P(__file__).resolve().parents[2]
    def source_identity():
        def git(*args):return subprocess.check_output(['git',*args],cwd=source,text=True).strip()
        require(not git('diff','--name-only','HEAD'),'tracked source must be frozen')
        return {'head':git('rev-parse','HEAD'),'tree':git('rev-parse','HEAD^{tree}')}
    def verify_pins():
        for role,p in c['pins'].items():
            path=P(p['path']);require(path.is_file() and not path.is_symlink(),'pinned regular file')
            data=path.read_bytes();require(sha(data)==p['sha256'],'pin changed: '+role)
            if role in ['publisher','runtime','reference']:require(data[:4]==b'\x7fELF','native ELF identity')
            elif role=='oracle':require(data.startswith(b'#!/usr/bin/env python3\n'),'oracle script identity')
        for name,expected in c['helperFiles'].items():require(sha((source/name).read_bytes())==expected,'helper pin changed')
    require(source_identity()==c['source'],'source identity');verify_pins()
    fixtures=P(c['fixturesPath']);require(sha(fixtures.read_bytes())==c['fixturesSha256'],'actual prepared fixture manifest')
    cases=json.loads(fixtures.read_text())['cases'];require([(p['shape'],p['enabled']) for p in cases]==[('A',False),('A',True),('B',False),('B',True)],'four frozen cases')
    def verify_case(case):
        require(tree(P(case['path']))==case['files'],'prepared source tree')
        for field in ['expectedTiming','expectedRoute']:
            p=P(case[field]);require(p.is_file() and not p.is_symlink() and sha(p.read_bytes())==case[field+'Sha256'],'sealed '+field)
    for case in cases:verify_case(case)
    put(root/'intentions.json',{'config':c,'cases':cases,'maximum':{'publisher':4,'reference':4,'runtime':4,'oracle':4},'bankStates':4,'bankEdges':5,'scriptStatesExercised':2,'scriptTransitions':2,'automaticRetries':0})
    runs=[];results=[];pairs={}
    def run(label,role,args,cwd):
        require(len(runs)<16 and sum(x['role']==role for x in runs)<4,'frozen per-role budget')
        argv=([c['python'],c['pins']['oracle']['path']] if role=='oracle' else [c['pins'][role]['path']])+list(map(str,args))
        rec={'label':label,'role':role,'argv':argv,'cwd':str(cwd)};runs.append(rec);put(root/'processes.json',runs)
        with (cwd/(role+'.stdout.log')).open('xb') as out,(cwd/(role+'.stderr.log')).open('xb') as err:
            child=subprocess.Popen(argv,cwd=cwd,stdout=out,stderr=err,start_new_session=True)
            try:
                rec.update(pid=child.pid,pgid=child.pid);put(root/'processes.json',runs);child.wait(timeout=300)
            finally:
                if child.poll() is None or not absent(-child.pid):
                    rec['forced']=True
                    try:os.killpg(child.pid,signal.SIGTERM)
                    except ProcessLookupError:pass
                    try:child.wait(timeout=5)
                    except subprocess.TimeoutExpired:pass
                    if not absent(-child.pid):
                        try:os.killpg(child.pid,signal.SIGKILL)
                        except ProcessLookupError:pass
                    child.wait(timeout=5)
                    deadline=time.monotonic()+5
                    while not absent(-child.pid) and time.monotonic()<deadline:time.sleep(.025)
                rec.update(exit=child.returncode,processAbsent=absent(child.pid),groupAbsent=absent(-child.pid));put(root/'processes.json',runs)
        require(rec['exit']==0 and not rec.get('forced') and rec['processAbsent'] and rec['groupAbsent'],'native/independent child failure: '+label)
    try:
        for case in cases:
            label=case['shape']+('-enabled' if case['enabled'] else '-bypass');work=root/label;work.mkdir();raw=P(case['path'])
            timing=AuthoredTiming((raw/'project.toml').read_bytes()).expectation();expected=P(case['expectedTiming'])
            require(json.loads(expected.read_text())==timing,'independent source-derived fixture facts')
            normalized=tomllib.loads((raw/'project.toml').read_text())
            for row in normalized['author_metadata']:
                if row['id']=='bugu.fixed-sidechain.v1':
                    definition=json.loads(row['value']);require(definition['sidechain_enabled']==case['enabled'],'pair sidechain flag');definition['sidechain_enabled']=False;row['value']=json.dumps(definition,sort_keys=True)
            pair_identity={'source':normalized,'retained':{k:v for k,v in case['files'].items() if k!='project.toml'}}
            if case['shape'] in pairs:require(pairs[case['shape']]['identity']==pair_identity,'pair differs beyond enabled')
            bundle=work/'bundle';reference=work/'reference';render=work/'render';report=work/'oracle.json'
            run(label+'-publish','publisher',['--project',raw,'--policy','authored-policy.json','--output-dir',bundle],work)
            run(label+'-reference','reference',['--bank',bundle/'bank.smebank','--expected-timing',expected,'--output-dir',reference],work)
            run(label+'-runtime','runtime',['--bundle',bundle,'--output-dir',render],work)
            run(label+'-oracle','oracle',['--bundle',bundle,'--project',raw,'--render',render,'--reference',reference,'--expected-timing',expected,'--expected-route',case['expectedRoute'],'--expect-enabled',str(case['enabled']).lower(),'--expect-gain-db','-3','--report',report],work)
            q=json.loads(report.read_text());require(q['result']=='passed','oracle failed');verify_case(case);require(q['timing_source']['source_sha256']==sha((raw/'project.toml').read_bytes()),'individual timing source identity')
            if case['enabled']:
                off=pairs[case['shape']]['oracle'];require(off['wav_sha256']!=q['wav_sha256'],'actual on/off output difference')
                require(off['metrics']['compressed_frames']==0 and q['metrics']['compressed_frames']>0,'actual fixed-DSP effect')
                require({k:v for k,v in off['timing_source'].items() if k!='source_sha256'}=={k:v for k,v in q['timing_source'].items() if k!='source_sha256'},'same complete timing facts; only whole-source enabled metadata hash differs')
            else:pairs[case['shape']]={'identity':pair_identity,'oracle':q}
            results.append({'case':label,'oracle':q});put(root/'results.json',results)
        require(len(runs)==16 and all(sum(x['role']==role for x in runs)==4 for role in ['publisher','reference','runtime','oracle']),'exact16 calls')
        put(root/'summary.json',{'status':'passed','cases':4,'calls':16,'publisher':4,'reference':4,'runtime':4,'oracle':4,'bankStates':4,'bankEdges':5,'scriptStatesExercised':2,'scriptTransitions':2})
    except Exception as error:
        put(root/'summary.json',{'status':'failed','primaryFailure':repr(error),'runs':runs});raise
    finally:
        try:
            for case in cases:verify_case(case)
            checks={'source':source_identity(),'preparedTreesUnchanged':all(tree(P(p['path']))==p['files'] for p in cases)}
            verify_pins();checks['pinsUnchanged']=True;put(root/'after-checks.json',checks)
            require(checks['source']==c['source'] and checks['preparedTreesUnchanged'],'post-run identity')
        except Exception as error:
            prior=json.loads((root/'summary.json').read_text()) if (root/'summary.json').exists() else {'runs':runs}
            put(root/'summary.json',{**prior,'status':'failed','postRunIdentityError':repr(error)});raise

if __name__=='__main__':main()
