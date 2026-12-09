#!/usr/bin/env python3
"""Prepare two authentic synthetic projects, optionally reusing sealed creator output.
No runtime, replacement, media conversion, or retry. CONFIG NEW_ROOT.
Requires explicit coordinator authorization. History/layout saved later via HTTP.
"""
import hashlib, importlib.util, json, math, os, pathlib, shutil, signal, struct, subprocess, sys
P=pathlib.Path
mode=os.environ.get('BUGU_STINGER_FIXTURE_APPROVED');assert mode in ['two-create-two-init-v1','two-sealed-prepared-two-init-v1']
config=json.loads(P(sys.argv[1]).read_text());root=P(sys.argv[2]).resolve();root.mkdir(mode=0o700)
module=P(__file__).resolve().parents[2]/'sme_debug/constant_tempo_stinger_bundle_v1_qualification.py'
spec=importlib.util.spec_from_file_location('fixture_source',module);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
sha=lambda b:hashlib.sha256(b).hexdigest()
def put(p,v):p.write_text(json.dumps(v,indent=2)+'\n')
def tree(p):return {str(x.relative_to(p)):sha(x.read_bytes()) for x in sorted(p.rglob('*')) if x.is_file()}
pins={'creator':config['creator'],'author':config['executables']['constantTempoStingerProjectV1']};reuse=mode=='two-sealed-prepared-two-init-v1';ceiling=2 if reuse else 4
if reuse:assert [p['bpm'] for p in config['preparedProjects']]==[128,150]
for pin in pins.values():assert sha(P(pin['path']).read_bytes())==pin['sha256']
runs=[]
def run(label,role,args):
 assert len(runs)<ceiling
 if reuse:assert role=='author' and args[:2]==['--operation','init'], 'Sealed reuse allows init only, never creator'
 rec={'label':label,'argv':[pins[role]['path'],*map(str,args)],'cwd':str(root)};runs.append(rec);put(root/'processes.json',runs)
 with (root/(label+'.stdout.log')).open('wb') as out,(root/(label+'.stderr.log')).open('wb') as err:
  proc=subprocess.Popen(rec['argv'],cwd=root,stdout=out,stderr=err,start_new_session=True);rec.update(pid=proc.pid,pgid=proc.pid);put(root/'processes.json',runs)
  try:proc.wait(timeout=300)
  except subprocess.TimeoutExpired:
   rec['timed_out']=True;os.killpg(proc.pid,signal.SIGTERM)
   try:proc.wait(timeout=5)
   except subprocess.TimeoutExpired:os.killpg(proc.pid,signal.SIGKILL);proc.wait(timeout=5)
  rec['exit']=proc.returncode
  for key,pid in [('process_absent',proc.pid),('group_absent',-proc.pid)]:
   try:os.kill(pid,0);rec[key]=False
   except ProcessLookupError:rec[key]=True
 put(root/'processes.json',runs);assert rec['exit']==0 and not rec.get('timed_out') and rec['process_absent'] and rec['group_absent'],rec
put(root/'intentions.json',{'pins':pins,'module':str(module),'moduleSha256':sha(module.read_bytes()),'nativeCeiling':ceiling,'reuseSealedPrepared':reuse,'runtimeCalls':0,'syntheticLicense':'CC0 deterministic qualification PCM; not user media'})
projects=[]
try:
 for bpm in [128,150]:
  if reuse:
   entry=next(p for p in config['preparedProjects'] if p['bpm']==bpm);prepared=P(entry['path']).resolve();assert not (prepared/'qualification-policy.json').exists();assert tree(prepared)==entry['files'], 'Prepared source hash mismatch';assert not any(p.is_symlink() for p in prepared.rglob('*'));put(root/f'prepared-{bpm}-readback.json',entry)
  else:
   bar=m.BARS[bpm];inp=root/f'inputs-{bpm}';inp.mkdir();scenes=[]
   for i,name in enumerate(['explore','tension','combat','dialogue']):
    stems=[]
    for j,stem in enumerate(['harmony','bass','motif','percussion']):
     index=i*4+j;period=96+index*8;cycle=[round(900*math.sin(2*math.pi*k/period)) for k in range(period)]
     pcm=b''.join(struct.pack('<h',cycle[k%period]) for k in range(bar*4));wav=b'RIFF'+struct.pack('<I',36+len(pcm))+b'WAVEfmt '+struct.pack('<IHHIIHH',16,1,1,48000,96000,2,16)+b'data'+struct.pack('<I',len(pcm))+pcm
     filename=f'stem-{index}.wav';(inp/filename).write_bytes(wav);stems.append({'name':stem,'path':filename,'license':'Original deterministic qualification PCM; CC0'})
    scenes.append({'name':name,'stems':stems})
   recipe={'schema':'bugu.sme.scene-recipe/constant-tempo-v1','profile':'bounded-directed-constant-tempo/v1','bpm':bpm,'generation':81,'project_name':f'replacement-qualification-{bpm}','timing':{'sample_rate_hz':48000,'channels':1,'loop_start':0,'loop_end':bar*4,'entry_frame':0,'exit_frame':bar,'fade_frames':6000,'render_quantum':256},'preview_preset':'two-cycles-v1','scenes':scenes};put(inp/'recipe.json',recipe)
   prepared=root/f'prepared-{bpm}';run(f'{bpm}-create','creator',['create-scene',(inp/'recipe.json').relative_to(root),'--into',prepared.relative_to(root)])
  raw=root/f'raw-stinger-{bpm}';shutil.copytree(prepared,raw);old=m.wav();(raw/'qualification-overlay.wav').write_bytes(old);(raw/'project.toml').write_text(m.source_with_overlay((raw/'project.toml').read_text(),'next_beat',old))
  init=root/f'initialized-{bpm}';run(f'{bpm}-init','author',['--operation','init','--project',raw,'--policy','constant-tempo-author.json','--output-dir',init])
  # Different duration and every sample waveform, not merely a longer old sound.
  frames={128:12288,150:16384}[bpm];new=bytearray(m.wav(frames));
  for i in range(frames):struct.pack_into('<h',new,44+2*i,((i*(131+bpm)+37*bpm)%18001)-9000)
  replacement=root/f'replacement-{bpm}.wav';replacement.write_bytes(new);assert sha(new)!=sha(old)
  paths=[str(p.relative_to(init)) for p in init.rglob('*.wav') if p.name!='qualification-overlay.wav'];assert len(paths)==16
  projects.append({'bpm':bpm,'path':str(init),'replacementWav':str(replacement),'sceneRelativePaths':sorted(paths),'fixtureSha256':tree(init),'replacementSha256':sha(new)})
 assert len(runs)==ceiling
 if reuse:
  for p in config['preparedProjects']:assert tree(P(p['path']))==p['files']
 for pin in pins.values():assert sha(P(pin['path']).read_bytes())==pin['sha256']
 put(root/'config.json',{**config,'projects':projects});put(root/'report.json',{'status':'passed','nativeInvocations':len(runs),'runtimeCalls':0,'projects':projects,'inputHashes':tree(root)})
except Exception as e:put(root/'failure.json',{'error':str(e),'runs':runs});raise
