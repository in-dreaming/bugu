#!/usr/bin/env python3
"""Exactly20 author invocations: 128 read+8(save/read),150 read+1(save/read).
No create, init, checkpoint, runtime or retry. Existing initialized fixtures immutable.
CONFIG NEW_ROOT. Requires explicit coordinator permission.
"""
import pathlib,json,hashlib,os,subprocess,signal,sys
P=pathlib.Path
assert os.environ.get('BUGU_STINGER_CHECKPOINT_PREPARE_APPROVED')=='twenty-author-zero-runtime'
c=json.loads(P(sys.argv[1]).read_text());root=P(sys.argv[2]).resolve();root.mkdir(mode=0o700);pin=c['executables']['constantTempoStingerProjectV1'];sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
assert sha(P(pin['path']))==pin['sha256'];assert [p['bpm'] for p in c['projects']]==[128,150]
def put(p,x):p.write_text(json.dumps(x,indent=2)+'\n')
def tree(p):
 assert not any(f.is_symlink() for f in p.rglob('*'))
 return {str(f.relative_to(p)):sha(f) for f in sorted(p.rglob('*')) if f.is_file()}
runs=[];prepared=[]
def run(label,args):
 assert len(runs)<20;assert args[0]=='--operation' and args[1] in ['read','save'];entry={'label':label,'argv':[pin['path'],*map(str,args)],'cwd':str(root)};runs.append(entry);put(root/'processes.json',runs)
 with (root/(label+'.stdout.log')).open('wb') as out,(root/(label+'.stderr.log')).open('wb') as err:
  p=subprocess.Popen(entry['argv'],stdout=out,stderr=err,cwd=root,start_new_session=True);entry.update(pid=p.pid,pgid=p.pid);put(root/'processes.json',runs)
  try:p.wait(timeout=300)
  except subprocess.TimeoutExpired:
   entry['timed_out']=True;os.killpg(p.pid,signal.SIGTERM)
   try:p.wait(timeout=5)
   except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait(timeout=5)
 entry['exit']=p.returncode
 for k,pid in [('process_absent',p.pid),('group_absent',-p.pid)]:
  try:os.kill(pid,0);entry[k]=False
  except ProcessLookupError:entry[k]=True
 put(root/'processes.json',runs);assert entry['exit']==0 and not entry.get('timed_out') and entry['process_absent'] and entry['group_absent'],entry
 return json.loads((root/(label+'.stdout.log')).read_text())
put(root/'intentions.json',{'maximumAuthor':20,'runtime':0,'creator':0,'init':0,'pin':pin,'projects':c['projects']})
try:
 for fixture in c['projects']:
  bpm=fixture['bpm'];original=P(fixture['path']);before=tree(original);assert before==fixture['fixtureSha256'];current=original;d=run(f'{bpm}-read-initial',['--operation','read','--project',current]);assert d['generation']==0
  oldOverlay=d['stinger_overlay']['definition'];wavs={p:sha(original/p) for p in [*fixture['sceneRelativePaths'],json.loads(oldOverlay)['source_path']]};assert len(wavs)==17
  for generation in range(1,(8 if bpm==128 else 1)+1):
   state=d['states'][0];layer=state['layers'][0];gain=-6 if layer['gain_db']==-3 else -3
   action={'operation':'set_layer_gain','expected_revision':d['document_revision'],'expected_source_sha256':d['draft_sha256'],'set_layer_gain':{'state':state['id'],'segment':state['segment_id'],'layer':layer['id'],'expected_gain_db':layer['gain_db'],'gain_db':gain}}
   plan={'schema':'bugu.sme.scene-edit/v3','expected_project_sha256':d['base_project_sha256'],'expected_policy_sha256':d['policy_sha256'],'expected_provenance_sha256':d['authority_sha256'],'expected_revision':d['saved_revision'],'actions':[action]};planpath=root/f'{bpm}-generation-{generation}.plan.json';put(planpath,plan);dest=root/f'{bpm}-generation-{generation}'
   receipt=run(f'{bpm}-save-{generation}',['--operation','save','--project',current,'--plan',planpath,'--output-dir',dest]);assert receipt['generation']==generation and receipt['runtime_qualified'] is False
   current=dest;d=run(f'{bpm}-read-{generation}',['--operation','read','--project',current]);assert d['generation']==generation and d['can_undo'] and not d['dirty'];assert d['stinger_overlay']['definition']==oldOverlay;assert all(sha(current/p)==v for p,v in wavs.items())
  assert tree(original)==before
  prepared.append({**fixture,'path':str(current),'fixtureSha256':tree(current),'preparationGeneration':d['generation'],'originalInput':str(original),'originalInputHashes':before,'allWavHashes':wavs})
 assert len(runs)==20 and sha(P(pin['path']))==pin['sha256'];put(root/'config.json',{**c,'projects':prepared});put(root/'report.json',{'status':'passed','authorInvocations':20,'runtime':0,'projects':prepared})
except Exception as e:put(root/'failure.json',{'error':str(e),'runs':runs});raise
