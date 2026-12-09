#!/usr/bin/env python3
"""Real native single-media publication, unchanged V3 reader and retained identities.
Each run uses independent byte-copied fixtures and preserves all raw evidence.
"""
import argparse, hashlib, json, math, shutil, struct, subprocess, tomllib
from pathlib import Path

def sha(b): return hashlib.sha256(b).hexdigest()
def inventory(p): return {str(f.relative_to(p)): ('directory' if f.is_dir() else sha(f.read_bytes())) for f in sorted(p.rglob('*'))}
def main():
    p=argparse.ArgumentParser()
    for n in ('updater','reader','ordinary','cue','boundary','pending_boundary','evidence'): p.add_argument('--'+n,type=Path,required=True)
    a=p.parse_args();
    for key in vars(a): setattr(a,key,getattr(a,key).resolve())
    a.evidence.mkdir(parents=True,exist_ok=False); results=[]
    def call(label,argv,ok=True):
        r=subprocess.run(list(map(str,argv)),capture_output=True,timeout=240)
        for ext,b in [('stdout',r.stdout),('stderr',r.stderr),('exit',str(r.returncode).encode()),('argv.json',json.dumps(list(map(str,argv))).encode())]: (a.evidence/(label+'.'+ext)).write_bytes(b)
        assert (r.returncode==0)==ok,(label,r.stderr.decode())
        results.append({'label':label,'exit':r.returncode})
        return json.loads(r.stdout) if ok else None
    def read(label,root,plan=None): return call(label,[a.reader,'--operation','read','--project',root]+(['--plan',plan] if plan else []))
    wav=bytearray(b'RIFF'+struct.pack('<I',768036)+b'WAVEfmt '+struct.pack('<IHHIIHH',16,1,1,48000,96000,2,16)+b'data'+struct.pack('<I',768000))
    wav.extend(b''.join(struct.pack('<h',int(math.sin(i*2*math.pi*240/48000)*700)) for i in range(384000)))
    input=a.evidence/'replacement.wav';input.write_bytes(wav)
    def request(root,draft,sound_index=0):
        m=json.loads((root/'source-provenance-v3.json').read_text())['sources'][sound_index]
        return {'schema':'bugu.sme.media-update-request/v1','sound':m['sound'],'expected_source_sha256':draft['draft_sha256'],'expected_media_sha256':m['sha256'],'input_bytes':len(wav),'input_sha256':sha(wav),'original_filename':'replacement.wav','license':'User declaration: recorded and owned by me'},m
    def update(label,root,req,plan=None,ok=True,inp=None,out=None):
        request_path=a.evidence/(label+'.request.json');request_path.write_text(json.dumps(req,separators=(',',':')))
        output=out or a.evidence/(label+'-output')
        receipt=call(label,[a.updater,'--project',root,'--request',request_path,'--input',inp or input,'--output-dir',output]+(['--plan',plan] if plan else []),ok)
        if not ok: assert not output.exists() if out is None else True
        return output,receipt,request_path
    for kind in ('ordinary','cue'):
        source=getattr(a,kind);source_inventory=inventory(source)
        root=a.evidence/(kind+'-input');shutil.copytree(source,root,copy_function=shutil.copyfile)
        assert all(f.stat().st_nlink==1 for f in root.rglob('*') if f.is_file())
        original=inventory(root);old=read(kind+'-before',root)
        clean_request,_=request(root,old);clean,_,_=update(kind+'-clean',root,clean_request);read(kind+'-clean-read',clean)
        plan={'schema':'bugu.sme.scene-edit/v3','expected_project_sha256':old['base_project_sha256'],'expected_policy_sha256':old['policy_sha256'],'expected_provenance_sha256':old['authority_sha256'],'expected_revision':old['saved_revision'],'actions':[{'operation':'set_node_position','expected_revision':old['document_revision'],'expected_source_sha256':old['draft_sha256'],'set_node_position':{'state':old['states'][0]['id'],'x':721,'y':259}}]}
        plan_path=a.evidence/(kind+'-plan.json');plan_path.write_text(json.dumps(plan,separators=(',',':')))
        draft=read(kind+'-draft',root,plan_path);req,target=request(root,draft)
        out,receipt,rp=update(kind+'-dirty',root,req,plan_path)
        fresh=read(kind+'-fresh',out)
        assert receipt['schema']=='bugu.sme.media-update-result/v1'
        assert receipt['current_project_sha256']==draft['draft_sha256']
        assert receipt['after_project_sha256']==fresh['draft_sha256']
        assert receipt['request_sha256']==sha(rp.read_bytes())
        assert receipt['before_media_sha256']==target['sha256'] and receipt['after_media_sha256']==sha(wav)
        assert receipt['plan_sha256']==sha(plan_path.read_bytes()) and receipt['plan_actions']==1
        assert receipt['original_modified'] is False and receipt['history_reset'] is True and receipt['old_history_migrated'] is False
        assert fresh['document_revision']==fresh['saved_revision']==1 and fresh['generation']==0
        assert not fresh['can_undo'] and not fresh['can_redo'] and not fresh['dirty']
        for field in ('states','edges','author_layout','initial_state','route','cue_timing'): assert fresh.get(field)==draft.get(field),field
        assert (out/target['path']).read_bytes()==wav
        parsed=tomllib.loads((out/'project.toml').read_text());snd=next(x for x in parsed['sounds'] if x['id']==target['sound'])
        assert snd['source_import']['source_hash']==sha(wav) and snd['source_import']['source_rate_hz']==48000
        assert snd['source_import']['loop']=={'start':0,'end':384000,'play_count':0}
        before_toml=tomllib.loads((root/'project.toml').read_text())
        for key in before_toml:
            if key not in ('sounds','author_metadata'): assert before_toml[key]==parsed[key],key
        for before_sound,after_sound in zip(before_toml['sounds'],parsed['sounds']):
            after_sound=dict(after_sound);before_sound=dict(before_sound)
            if after_sound['id']==target['sound']:
                actual_import=after_sound.pop('source_import');previous_import=before_sound.pop('source_import',None)
                if previous_import is not None:
                    previous_import=dict(previous_import);previous_import['source_hash']=sha(wav);assert actual_import==previous_import
            assert after_sound==before_sound
        ledger=json.loads((out/'media-source-ledger.json').read_text());assert len(ledger['sources'])==16
        assert receipt['ledger_sha256']==sha((out/'media-source-ledger.json').read_bytes())
        declarations=[x for x in ledger['sources'] if x['declaration']=='user_declared'];assert len(declarations)==1 and declarations[0]['license']==req['license']
        for path,value in original.items():
            if path not in ('project.toml','source-provenance-v3.json','.sme-v3-history/origin.toml','.sme-v3-history/journal.json',target['path']): assert inventory(out)[path]==value,path
        assert inventory(root)==original and inventory(source)==source_inventory
        req2,target2=request(out,fresh,1);out2,_,_=update(kind+'-second-sound',out,req2)
        fresh2=read(kind+'-second-read',out2);ledger2=json.loads((out2/'media-source-ledger.json').read_text())
        assert sum(x['declaration']=='user_declared' for x in ledger2['sources'])==2
        assert next(x for x in ledger2['sources'] if x['sound']==target['sound'])==declarations[0]
        assert (out2/target['path']).read_bytes()==wav
        if kind=='ordinary':
            for field,value in [('expected_source_sha256','0'*64),('expected_media_sha256','0'*64),('input_sha256','0'*64),('input_bytes',1),('sound','missing'),('original_filename','../bad.wav'),('license',''),('schema','bad')]:
                bad=dict(req2);bad[field]=value;update('reject-'+field,out,bad,ok=False)
            bad=dict(req2);bad['unexpected']=True;update('reject-extra-field',out,bad,ok=False)
            oversized=a.evidence/'oversized.wav';oversized.write_bytes(wav+b'!');bad=dict(req2,input_sha256=sha(wav+b'!'),input_bytes=len(wav)+1);update('reject-media-byte-budget',out,bad,ok=False,inp=oversized)
            oversized_request=dict(req2,license='x'*8192);update('reject-request-byte-budget',out,oversized_request,ok=False)
            malformed=a.evidence/'malformed.wav';malformed.write_bytes(wav[:-2]);bad=dict(req2,input_sha256=sha(wav[:-2]),input_bytes=len(wav)-2);update('reject-truncated-wav',out,bad,ok=False,inp=malformed)
            wrong=bytearray(wav);struct.pack_into('<I',wrong,24,44100);malformed2=a.evidence/'wrong-rate.wav';malformed2.write_bytes(wrong);bad=dict(req2,input_sha256=sha(wrong));update('reject-wrong-rate',out,bad,ok=False,inp=malformed2)
            route=dict(plan,actions=[],route=old['route']);route_path=a.evidence/'route-plan.json';route_path.write_text(json.dumps(route));req0,_=request(root,old);update('reject-route',root,req0,route_path,ok=False)
            update('reject-existing-output',out,req2,ok=False,out=out2)
            link=a.evidence/'input-symlink.wav';link.symlink_to(input);update('reject-input-symlink',out,req2,ok=False,inp=link)
            update('reject-output-inside-project',out,req2,ok=False,out=out/'nested')
            # Bind malformed semantic ledger into otherwise valid exact native
            # authority. The unchanged old reader accepts opaque retained bytes;
            # the update owner must reject these current-ledger claims itself.
            for mutation in ('duplicate','hash','baseline-null','schema'):
                forged=a.evidence/('ledger-'+mutation);shutil.copytree(out,forged,copy_function=shutil.copyfile)
                led=json.loads((forged/'media-source-ledger.json').read_text())
                if mutation=='duplicate': led['sources'][1]=led['sources'][0]
                elif mutation=='hash': led['sources'][1]['sha256']='0'*64
                elif mutation=='baseline-null': led['sources'][1]['license']=None
                else: led.pop('schema')
                data=json.dumps(led,separators=(',',':'),ensure_ascii=False).encode();(forged/'media-source-ledger.json').write_bytes(data)
                authority=json.loads((forged/'source-provenance-v3.json').read_text())
                entry=next(x for x in authority['retained_files'] if x['path']=='media-source-ledger.json');entry['bytes']=len(data);entry['sha256']=sha(data)
                (forged/'source-provenance-v3.json').write_text(json.dumps(authority,separators=(',',':'),ensure_ascii=False))
                forged_draft=read('ledger-'+mutation+'-oldreader',forged)
                forged_request,_=request(forged,forged_draft,1)
                update('reject-ledger-'+mutation,forged,forged_request,ok=False)

        assert inventory(root)==original
    boundary=a.evidence/'boundary-input';shutil.copytree(a.boundary,boundary,copy_function=shutil.copyfile)
    before=inventory(boundary);draft=read('boundary-before',boundary);req,_=request(boundary,draft)
    output,receipt,_=update('boundary-update',boundary,req)
    assert receipt['source_generation']==8 and receipt['source_history_actions']==64
    fresh=read('boundary-after',output);assert fresh['generation']==0 and fresh['document_revision']==1 and not fresh['can_undo']
    assert inventory(boundary)==before
    boundary=a.evidence/'pending-boundary-input';shutil.copytree(a.pending_boundary,boundary,copy_function=shutil.copyfile)
    before=inventory(boundary);old=read('pending-boundary-before',boundary)
    plan={'schema':'bugu.sme.scene-edit/v3','expected_project_sha256':old['base_project_sha256'],'expected_policy_sha256':old['policy_sha256'],'expected_provenance_sha256':old['authority_sha256'],'expected_revision':old['saved_revision'],'actions':[{'operation':'set_node_position','expected_revision':old['document_revision'],'expected_source_sha256':old['draft_sha256'],'set_node_position':{'state':old['states'][0]['id'],'x':811,'y':255}}]}
    plan_path=a.evidence/'pending-boundary-plan.json';plan_path.write_text(json.dumps(plan,separators=(',',':')))
    draft=read('pending-boundary-draft',boundary,plan_path);req,_=request(boundary,draft)
    output,receipt,_=update('pending-boundary-update',boundary,req,plan_path)
    assert receipt['source_generation']==7 and receipt['source_history_actions']==63 and receipt['plan_actions']==1
    fresh=read('pending-boundary-after',output);assert fresh['generation']==0 and fresh['document_revision']==1 and not fresh['can_undo']
    assert fresh['author_layout']==draft['author_layout'] and inventory(boundary)==before
    (a.evidence/'summary.json').write_text(json.dumps({'passed':True,'cases':results},indent=2)+'\n')
if __name__=='__main__': main()
