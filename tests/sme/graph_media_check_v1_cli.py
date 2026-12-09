#!/usr/bin/env python3
"""Nonpublishing mode, rejection recovery and exact candidate/publication binding."""
import argparse, hashlib, json, shutil, subprocess
from pathlib import Path

def sha(b): return hashlib.sha256(b).hexdigest()
def inventory(p): return {str(x.relative_to(p)): 'directory' if x.is_dir() else sha(x.read_bytes()) for x in sorted(p.rglob('*'))}
def main():
    p=argparse.ArgumentParser()
    for key in ('updater','reader','baseline','evidence'): p.add_argument('--'+key,type=Path,required=True)
    a=p.parse_args()
    for key in vars(a): setattr(a,key,getattr(a,key).resolve())
    a.evidence.mkdir(parents=True,exist_ok=False); results=[]
    def call(label,argv,ok=True):
        r=subprocess.run(list(map(str,argv)),capture_output=True,timeout=240)
        for ext,b in [('stdout',r.stdout),('stderr',r.stderr),('exit',str(r.returncode).encode()),('argv.json',json.dumps(list(map(str,argv))).encode())]: (a.evidence/(label+'.'+ext)).write_bytes(b)
        assert r.returncode==(0 if ok else 1),(label,r.returncode,r.stderr)
        if not ok: assert not r.stdout
        results.append({'label':label,'exit':r.returncode})
        return json.loads(r.stdout) if ok else None
    for kind in ('ordinary','cue'):
        root=a.baseline/(kind+'-input')
        assert all(x.stat().st_nlink==1 for x in root.rglob('*') if x.is_file())
        plan=a.evidence/(kind+'-plan.json');shutil.copyfile(a.baseline/(kind+'-plan.json'),plan)
        request=a.evidence/(kind+'-request.json');shutil.copyfile(a.baseline/(kind+'-dirty.request.json'),request)
        wav=a.evidence/(kind+'-input.wav');shutil.copyfile(a.baseline/'replacement.wav',wav)
        base=[a.updater,'--project',root,'--plan',plan,'--request',request,'--input',wav]
        before=inventory(root); directories={str(x) for x in a.evidence.rglob('*') if x.is_dir()}
        if kind=='ordinary':
            bad=a.evidence/'bad.wav';bad.write_bytes(wav.read_bytes()[:-2]);req=json.loads(request.read_text());req.update(input_bytes=bad.stat().st_size,input_sha256=sha(bad.read_bytes()));badrequest=a.evidence/'bad-request.json';badrequest.write_text(json.dumps(req))
            call('reject-canonical-wav',[a.updater,'--project',root,'--plan',plan,'--request',badrequest,'--input',bad,'--check-only'],False)
            counter=dict(json.loads(request.read_text()),expected_source_sha256='0'*64);counterrequest=a.evidence/'counter-request.json';counterrequest.write_text(json.dumps(counter))
            call('reject-stale-candidate',[a.updater,'--project',root,'--plan',plan,'--request',counterrequest,'--input',wav,'--check-only'],False)
            call('reject-mode-conflict',base+['--check-only','--output-dir',a.evidence/'forbidden'],False)
            call('reject-missing-mode',base,False)
            assert not (a.evidence/'forbidden').exists()
        checked=call(kind+'-check',base+['--check-only'])
        assert checked['schema']=='bugu.sme.media-update-check-result/v1' and checked['project_published'] is False and checked['history_reset'] is False
        assert inventory(root)==before and directories=={str(x) for x in a.evidence.rglob('*') if x.is_dir()}
        output=a.evidence/(kind+'-updated');published=call(kind+'-publish',base+['--output-dir',output])
        for field,value in checked.items():
            if field not in ('schema','project_published','history_reset'): assert published[field]==value,field
        assert published['project_published'] and published['history_reset']
        fresh=call(kind+'-oldreader',[a.reader,'--operation','read','--project',output])
        assert fresh['draft_sha256']==checked['after_project_sha256'] and fresh['document_revision']==1 and fresh['generation']==0
        assert inventory(root)==before
    # Reuse already byte-copied nlink1 frozen fixtures read-only. Each negative
    # writes fresh logs and gets a fresh absent output, never old evidence.
    for command in sorted(a.baseline.glob('reject-*.argv.json')):
        label=command.name.removesuffix('.argv.json');argv=json.loads(command.read_text());argv[0]=str(a.updater)
        project_index=argv.index('--project')+1;output_index=argv.index('--output-dir')+1
        if label in ('reject-existing-output','reject-output-inside-project'):
            argv[project_index]=str(a.evidence/'ordinary-updated')
            argv[output_index]=str(a.evidence/'ordinary-updated') if label=='reject-existing-output' else str(a.evidence/'ordinary-updated'/'forbidden-nested')
        else: argv[output_index]=str(a.evidence/(label+'-forbidden'))
        project=Path(argv[project_index]);before=inventory(project)
        assert all(x.stat().st_nlink==1 for x in project.rglob('*') if x.is_file())
        directories={str(x) for x in a.evidence.rglob('*') if x.is_dir()}
        call('replay-'+label,argv,False)
        assert directories=={str(x) for x in a.evidence.rglob('*') if x.is_dir()}
        old_error=(a.baseline/(label+'.stderr')).read_text().split(':',1)[0]
        new_error=(a.evidence/('replay-'+label+'.stderr')).read_text().split(':',1)[0]
        assert old_error==new_error,(label,old_error,new_error)
        assert inventory(project)==before
        if label!='reject-existing-output': assert not Path(argv[output_index]).exists()
    for label,generation,history,pending in [('boundary-update',8,64,0),('pending-boundary-update',7,63,1)]:
        argv=json.loads((a.baseline/(label+'.argv.json')).read_text());argv[0]=str(a.updater)
        project=Path(argv[argv.index('--project')+1]);before=inventory(project)
        assert all(x.stat().st_nlink==1 for x in project.rglob('*') if x.is_file())
        output_index=argv.index('--output-dir');check_argv=argv[:output_index]+argv[output_index+2:]+['--check-only']
        check=call(label+'-check',check_argv)
        argv[output_index+1]=str(a.evidence/(label+'-output'));published=call(label+'-publish',argv)
        assert published['source_generation']==generation and published['source_history_actions']==history and published['plan_actions']==pending
        for field,value in check.items():
            if field not in ('schema','project_published','history_reset'): assert published[field]==value,field
        call(label+'-oldreader',[a.reader,'--operation','read','--project',argv[output_index+1]])
        assert inventory(project)==before
    (a.evidence/'summary.json').write_text(json.dumps({'passed':True,'updater_sha256':sha(a.updater.read_bytes()),'cases':results},indent=2)+'\n')
if __name__=='__main__': main()
