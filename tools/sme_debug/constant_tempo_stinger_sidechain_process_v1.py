#!/usr/bin/env python3
"""Bounded four-case source/bundle/runtime/independent-PCM qualification.
CONFIG NEW_ROOT. Never initializes or rewrites an authorized source project.
Requires coordinator approval and frozen pins. First failure stops, no retry.
"""
import hashlib,json,pathlib,subprocess,sys,os,signal,shutil,math,struct
P=pathlib.Path
assert os.environ.get('BUGU_TEMPO_SIDECHAIN_APPROVED')=='four-cases-no-retry'
c=json.loads(P(sys.argv[1]).read_text());root=P(sys.argv[2]).resolve();root.mkdir(mode=0o700)
sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
def put(p,v):p.write_text(json.dumps(v,indent=2)+'\n')
def tree(p):
 assert not any(f.is_symlink() for f in p.rglob('*'))
 return {str(f.relative_to(p)):sha(f) for f in sorted(p.rglob('*')) if f.is_file()}
for pin in c['pins'].values():assert sha(P(pin['path']))==pin['sha256']
assert [p['bpm'] for p in c['projects']]==[128,150]
assert c['expectedRoute']==['explore','tension','combat','dialogue','explore','tension','combat','dialogue','explore']
route=root/'expected-route.json';put(route,c['expectedRoute']);runs=[];results=[];before={p['path']:tree(P(p['path'])) for p in c['projects']};toolBefore={str(p):sha(p) for p in [P(__file__).resolve(),P(c['pins']['oracle']['path'])]}
def run(label,argv,cwd):
 assert len(runs)<16
 e={'label':label,'argv':list(map(str,argv)),'cwd':str(cwd)};runs.append(e);put(root/'processes.json',runs)
 with (root/(label+'.stdout.log')).open('xb') as out,(root/(label+'.stderr.log')).open('xb') as err:
  p=subprocess.Popen(e['argv'],cwd=cwd,stdout=out,stderr=err,start_new_session=True);e.update(pid=p.pid,pgid=p.pid);put(root/'processes.json',runs)
  try:p.wait(timeout=300)
  except subprocess.TimeoutExpired:
   e['timed_out']=True;os.killpg(p.pid,signal.SIGTERM)
   try:p.wait(timeout=5)
   except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait(timeout=5)
 e['exit']=p.returncode
 for key,pid in [('process_absent',p.pid),('group_absent',-p.pid)]:
  try:os.kill(pid,0);e[key]=False
  except ProcessLookupError:e[key]=True
 put(root/'processes.json',runs)
 assert e['exit']==0 and not e.get('timed_out') and e['process_absent'] and e['group_absent'],e
samples=[round(23000*math.sin(2*math.pi*i/97)) for i in range(8192)]
data=struct.pack('<8192h',*samples);audio=b'RIFF'+struct.pack('<I',36+len(data))+b'WAVEfmt '+struct.pack('<IHHIIHH',16,1,1,48000,96000,2,16)+b'data'+struct.pack('<I',len(data))+data
put(root/'intentions.json',{'config':c,'maximum':{'publisher':4,'reference':4,'runtime':4,'oracle':4},'sourceBefore':before,'toolsBefore':toolBefore,'fixture':'synthetic CC0 sine period97 amplitude23000 PCM16 mono48k8192; retained creator16stems unchanged','scheduler':'64 lead +64 race, not DSP lookahead0; requires source pin binding'})
try:
 for source in c['projects']:
  bpm=source['bpm'];assert before[source['path']]==source['files'];pair=[];pair_inputs=[]
  for enabled in [False,True]:
   name=f'{bpm}-'+('enabled' if enabled else 'bypass');case=root/name;case.mkdir();raw=case/'raw';shutil.copytree(source['path'],raw);assert not any((raw/n).exists() for n in ['.sme-v3-history','source-provenance-v3.json','author-spec.json'])
   text=(raw/'project.toml').read_text();assert 'bugu.stinger-overlay.v1' not in text and 'bugu.fixed-sidechain.v1' not in text
   overlay={'schema':'bugu.sme.stinger-overlay-author/v1','stinger_id':'00000000000a7101','source_path':'qualification-overlay.wav','audio_sha256':hashlib.sha256(audio).hexdigest(),'frames':8192,'sync':'next_bar'}
   sidechain={'schema':'bugu.sme.fixed-sidechain-author/v1','profile':'v3_stinger_fixed_bus_sidechain_v1','music_gain_db':-3,'sidechain_enabled':enabled}
   for key,value in [('bugu.stinger-overlay.v1',overlay),('bugu.fixed-sidechain.v1',sidechain)]:text+='\n[[author_metadata]]\nid = '+json.dumps(key)+'\noptional = true\nvalue = '+json.dumps(json.dumps(value,separators=(',',':')))+'\n'
   (raw/'project.toml').write_text(text);(raw/'qualification-overlay.wav').write_bytes(audio);frozen=tree(raw);pair_inputs.append({'media':{k:v for k,v in frozen.items() if k!='project.toml'},'sourceWithoutEnabled':text.replace('\\"sidechain_enabled\\":true','\\"sidechain_enabled\\":false')});put(case/'input-sha256.json',frozen)
   bundle=case/'bundle';reference=case/'reference';render=case/'render';report=case/'oracle.json'
   run(name+'-publish',[c['pins']['publisher']['path'],'--project',raw,'--policy','constant-tempo-author.json','--trigger-at-frame','2048','--output-dir',bundle],case)
   run(name+'-reference',[c['pins']['reference']['path'],'--bank',bundle/'scene/bank.smebank','--expected-bpm',bpm,'--output-dir',reference],case)
   run(name+'-runtime',[c['pins']['runtime']['path'],'--bundle',bundle,'--output-dir',render],case)
   run(name+'-oracle',[sys.executable,c['pins']['oracle']['path'],'--bundle',bundle,'--project',raw,'--render',render,'--reference',reference,'--expected-route',route,'--expected-bpm',bpm,'--expect-gain-db','-3','--expect-enabled',str(enabled).lower(),'--report',report],case)
   q=json.loads(report.read_text());assert q['result']=='passed';assert tree(raw)==frozen;pair.append(q);results.append({'case':name,'oracle':q});put(root/'results.json',results)
  assert pair_inputs[0]==pair_inputs[1],'pair differs beyond enabled flag'
  assert pair[0]['wav_sha256']!=pair[1]['wav_sha256'],'enabled output must differ from bypass'
  assert pair[0]['metrics']['compressed_frames']==0 and pair[1]['metrics']['compressed_frames']>0
  assert pair[0]['overlay_onset']==pair[1]['overlay_onset'] and pair[0]['overlay_terminal']==pair[1]['overlay_terminal']
 for p in c['projects']:assert tree(P(p['path']))==before[p['path']]
 for pin in c['pins'].values():assert sha(P(pin['path']))==pin['sha256']
 assert all(sha(P(p))==h for p,h in toolBefore.items()) and len(runs)==16
 put(root/'summary.json',{'status':'passed','cases':4,'publisher':4,'reference':4,'runtime':4,'oracle':4,'sourceUnchanged':True,'pinsUnchanged':True,'processes':runs})
except Exception as e:put(root/'summary.json',{'status':'failed','error':str(e),'processes':runs});raise
