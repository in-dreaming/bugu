#!/usr/bin/env python3
"""Authorized preparation only: old Stinger read/preview/save/read, twice.
CONFIG FRESH_ROOT. No TOML/authority editing, init, combo creation or runtime.
Generated HTTP config requires separate frozen-source/pins review and approval.
"""
import hashlib, json, os, pathlib, signal, subprocess, sys, time
P = pathlib.Path
assert os.environ.get('BUGU_SIDECHAIN_FIXTURE_APPROVED') == 'two-old-author-next-bar-save-v1'
assert len(sys.argv) == 3
config = json.loads(P(sys.argv[1]).read_text())
root = P(sys.argv[2]).resolve(); root.mkdir(mode=0o700)
sha = lambda b: hashlib.sha256(b).hexdigest()
def put(name, value): (root/name).write_text(json.dumps(value, indent=2)+'\n')
def tree(p):
 assert p.is_dir() and not p.is_symlink()
 result = {}
 for f in sorted(p.rglob('*')):
  assert not f.is_symlink()
  if f.is_file(): result[str(f.relative_to(p))] = sha(f.read_bytes())
 return result
def absent(pid):
 try: os.kill(pid, 0); return False
 except ProcessLookupError: return True
author = config['executables']['constantTempoStingerProjectV1']
def pin():
 b=P(author['path']).read_bytes(); assert b[:4]==b'\x7fELF' and sha(b)==author['sha256']
source = P(__file__).resolve().parents[3]
def identity():
 def git(*args): return subprocess.check_output(['git',*args],cwd=source,text=True).strip()
 assert git('diff','--name-only','HEAD') == ''
 return {'head':git('rev-parse','HEAD'),'tree':git('rev-parse','HEAD^{tree}')}
assert identity()==config['source']; pin()
assert [p['bpm'] for p in config['projects']]==[128,150]
runs=[]; projects=[]
def run(label, args):
 assert len(runs)<8
 rec={'label':label,'argv':[author['path'],*map(str,args)],'cwd':str(root)}
 runs.append(rec); put('processes.json',runs)
 with (root/(label+'.stdout.log')).open('wb') as out, (root/(label+'.stderr.log')).open('wb') as err:
  proc=subprocess.Popen(rec['argv'],cwd=root,stdout=out,stderr=err,start_new_session=True)
  try:
   rec.update(pid=proc.pid,pgid=proc.pid); put('processes.json',runs)
   proc.wait(timeout=300)
  finally:
   if proc.poll() is None or not absent(-proc.pid):
    rec['forced']=True
    try: os.killpg(proc.pid,signal.SIGTERM)
    except ProcessLookupError: pass
    try: proc.wait(timeout=5)
    except subprocess.TimeoutExpired: pass
    if not absent(-proc.pid):
     try: os.killpg(proc.pid,signal.SIGKILL)
     except ProcessLookupError: pass
    proc.wait(timeout=5)
    deadline=time.monotonic()+5
    while not absent(-proc.pid) and time.monotonic()<deadline: time.sleep(.025)
   rec.update(exit=proc.returncode,processAbsent=absent(proc.pid),groupAbsent=absent(-proc.pid))
   put('processes.json',runs)
 assert rec['exit']==0 and not rec.get('forced') and rec['processAbsent'] and rec['groupAbsent'], rec
 return json.loads((root/(label+'.stdout.log')).read_text())
put('intentions.json',{'config':config,'authorCalls':8,'sequencePerBpm':['read','preview with one sync action','save to fresh output','read saved output'],'runtime':0,'directAuthorityEdits':False})
try:
 for p in config['projects']:
  bpm=p['bpm']; original=P(p['path']).resolve(); before=tree(original); assert before==p['fixtureSha256']
  d=run(f'{bpm}-read',['--operation','read','--project',original])
  assert d['generation']==0 and not d['dirty']
  definition=json.loads(d['stinger_overlay']['definition']); assert definition['sync']=='next_beat'
  replacement={**definition,'sync':'next_bar'}
  action={'operation':'set_stinger_overlay','expected_revision':d['document_revision'],'expected_source_sha256':d['draft_sha256'],'set_stinger_overlay':{'definition':json.dumps(replacement,separators=(',',':'))}}
  plan={'schema':'bugu.sme.scene-edit/v3','expected_project_sha256':d['base_project_sha256'],'expected_policy_sha256':d['policy_sha256'],'expected_provenance_sha256':d['authority_sha256'],'expected_revision':d['saved_revision'],'actions':[action]}
  plan_file=root/f'{bpm}-plan.json'; plan_file.write_text(json.dumps(plan))
  preview=run(f'{bpm}-preview',['--operation','preview','--project',original,'--plan',plan_file])
  assert json.loads(preview['stinger_overlay']['definition'])==replacement
  saved=root/f'saved-next-bar-{bpm}'
  receipt=run(f'{bpm}-save',['--operation','save','--project',original,'--plan',plan_file,'--output-dir',saved])
  assert receipt['compile_validation']=='constant_tempo_stinger_inner' and receipt['runtime_qualified'] is False
  reopened=run(f'{bpm}-reopen',['--operation','read','--project',saved])
  assert not reopened['dirty'] and reopened['generation']==1 and reopened['can_undo']
  assert reopened['draft_sha256']==preview['draft_sha256']
  assert json.loads(reopened['stinger_overlay']['definition'])==replacement
  for key in ['states','edges','initial_state','author_layout','constant_tempo','policy_sha256']:
   assert reopened[key]==d[key],key
  after=tree(saved); wavs=[k for k in before if k.lower().endswith('.wav')]; assert len(wavs)==17
  for f in wavs: assert after[f]==before[f]
  retained=lambda files:{k:v for k,v in files.items() if k not in ['project.toml','source-provenance-v3.json'] and not k.startswith('.sme-v3-history/')}
  assert retained(after)==retained(before), 'Non-authority retained inputs must remain byte-identical'
  assert tree(original)==before
  provenance={'sourcePath':str(original),'sourceFiles':before,'sourceOverlay':definition,'savedOverlay':replacement,'author':author,'planSha256':sha(plan_file.read_bytes()),'savedTree':after,'generation':1}
  put(f'{bpm}-provenance.json',provenance)
  projects.append({**p,'path':str(saved),'fixtureSha256':after,'expectedGeneration':1,'triggerAtFrame':2048,'preparation':provenance})
 assert len(runs)==8
 for p in config['projects']: assert tree(P(p['path']))==p['fixtureSha256']
 assert identity()==config['source']; pin()
 put('http-config.json',{**config,'projects':projects,'fixtureScope':'old-author-next-bar-stable-admission-v1'})
 put('report.json',{'status':'passed','authorCalls':8,'runtime':0,'projects':projects,'source':config['source']})
except Exception as e:
 put('failure.json',{'error':repr(e),'runs':runs}); raise
finally:
 checks={}
 for p in config['projects']:
  try: checks[str(p['bpm'])]={'sourceUnchanged':tree(P(p['path']))==p['fixtureSha256']}
  except Exception as e: checks[str(p['bpm'])]={'error':repr(e)}
 try: checks['sourceIdentityUnchanged']=identity()==config['source']; pin(); checks['authorPinUnchanged']=True
 except Exception as e: checks['identityError']=repr(e)
 put('after-checks.json',checks)
 assert all(checks[str(p['bpm'])].get('sourceUnchanged') for p in config['projects']) and checks.get('sourceIdentityUnchanged') and checks.get('authorPinUnchanged'),checks
