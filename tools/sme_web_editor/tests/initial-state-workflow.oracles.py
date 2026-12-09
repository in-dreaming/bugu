#!/usr/bin/env python3
"""Independent initial-state source, runtime custody and PCM qualification.
Uses unchanged qualified native oracle; never derives route intent from runtime output.
"""
import sys
if not __debug__:
 raise SystemExit("Initial-state qualification requires assertions; Python -O/-OO is forbidden.")
import json,tomllib,importlib.util,hashlib
from pathlib import Path

def module(name,file):
 s=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file));m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
base=module('media_base','media-update-workflow.oracles.py')
runtime=module('runtime_base','runtime-export-v3.oracles.py')
sha,persist,invoke=base.sha,base.persist,base.invoke

def source(b,intent,fixtures):
 p=Path(b['project']);actual=tomllib.loads((p/'project.toml').read_text());original=Path(fixtures[b['profile']]);expected=tomllib.loads((original/'project.toml').read_text())
 initial=b['expectedInitial'];assert initial==('explore' if b['mode']=='original' else 'tension')
 expected['initial_state']=initial
 assert len(expected['themes'])==len(expected['fills'])==1
 expected['themes'][0]['initial_segment']='segment-'+str(intent['states'].index(initial))+'-'+initial
 expected['fills'][0]['target_entry']='entry-'+str(intent['states'].index(initial))+'-'+initial
 if b['profile']=='cue':
  for marker in expected['cues']:
   if marker['kind']=='exit':marker['tick']=intent['cueTicks'][intent['states'].index(marker['id'].split('-',2)[2])]
 assert actual==expected,(b['name'],'Semantic changes beyond exactly three initial references and preauthored Cue ticks')
 assert sha(p/'author-spec.json')==sha(original/'author-spec.json')==b['policySha256']
 assert sha(p/'project.toml')==b['sourceSha256']
 media=[]
 for sound in expected['sounds']:
  file=sound['source'];assert sha(p/file)==sha(original/file);media.append({'sound':sound['id'],'path':file,'sha256':sha(p/file)})
 assert len(media)==16
 for file in ['media-source-ledger.json']:
  if (original/file).exists():assert (p/file).read_bytes()==(original/file).read_bytes()
 return {'name':b['name'],'initial':initial,'exactThreeInitialReferencesVerified':True,'allOtherSourceSemanticsUnchanged':True,'policyBytesUnchanged':True,'all16MediaBindingsAndBytesUnchanged':media}

def main():
 report_path=Path(sys.argv[1]);pin=json.loads(Path(sys.argv[2]).read_text());oracle=pin['path'];assert sha(oracle)==pin['sha256']
 report=json.loads(report_path.read_text());root=report_path.parent;intent=json.loads((root/'test-intentions.json').read_text());assert report['status']=='passed' and report['allOwnersAndNativeClosedAndAbsent']
 out=root/'independent-oracles';out.mkdir(mode=0o700);results=[];sources=[];negatives=[]
 try:
  for pair in report['sourcePairs']:
   before=(Path(pair['before'])/'project.toml').read_text();after=(Path(pair['after'])/'project.toml').read_text()
   expected=before.replace('initial_state = "explore"','initial_state = "tension"').replace('initial_segment = "segment-0-explore"','initial_segment = "segment-1-tension"')
   # Only the inert fill target changes, not transition targets with the same value.
   block='[[fills]]\nid = "unused-zero-step"\nsource_exit = "exit-3-dialogue"\nsteps = {first = 0, count = 0}\ntarget_entry = "entry-0-explore"'
   assert expected.count(block)==1
   expected=expected.replace(block,block.replace('entry-0-explore','entry-1-tension'))
   assert after==expected,(pair['profile'],'source bytes outside exactly three opening literals changed')
  for b in report['builds']:
   assert b['intendedStateIds']==intent['routes'][b['mode']]==json.loads(Path(b['expectedRoute']).read_text())
   assert b['expectedLayers']==intent['layers'] and b['expectedStateTrackCounts']==intent['counts']
   assert b.get('expectedExitTicks')==(intent['cueTicks'] if b['profile']=='cue' else None)
   sources.append(source(b,intent,report['fixtures']))
  persist(out/'source-semantics.json',sources)
  for entry in report['runtimeExports']:
   runtime.inspect(entry['inputPath'])
  candidates=report['builds']+[json.loads((Path(e['extract'])/'replay-build.json').read_text()) for e in report['runtimeExports']]
  for b in candidates:
   layer=next(l for l in intent['layers'] if l['id']=='layer-1-bass');name=b['name'];output=out/(name+'.json');args=base.arguments(oracle,b,layer,b['expectedRoute'],output);persist(out/(name+'-command.json'),args);code=invoke(args,out/(name+'.log'));assert code==0,(name,code);e=json.loads(output.read_text());metrics=base.verify(e,b);results.append({'name':name,'report':str(output),'sha256':sha(output),'metrics':metrics});persist(out/'progress.json',{'results':results,'negatives':negatives})
  b=next(b for b in candidates if b['name']=='ordinary-selected-custom');layer=intent['layers'][0]
  for name,route in [('wrong-original-opening',['explore','tension','combat']),('wrong-selected-route',['tension','dialogue','explore'])]:
   route_path=out/(name+'-route.json');persist(route_path,route);output=out/(name+'.json');args=base.arguments(oracle,b,layer,route_path,output);persist(out/(name+'-command.json'),args);code=invoke(args,out/(name+'.log'));assert code!=0;failure=json.loads(output.read_text());assert failure['result']=='failed';negatives.append({'name':name,'error':failure['error_name'],'exitCode':code})
  assert sha(oracle)==pin['sha256']
  summary={'status':'passed','sourceChecks':len(sources),'independentPcmChecks':len(results),'freshRuntimeConsumers':len(report['runtimeExports']),'negativeChecks':negatives,'oraclePin':pin,'results':results,'scope':'16 source files decoded/quality-hash checked and all active routed layer mixtures compared in stable and overlap regions; not all-frame or device listening proof.'}
  persist(out/'summary.json',summary);persist(root/'qualified-report.json',dict(report,independentPcmOracleRun=True,independentOracleSummary=summary));print(json.dumps({k:v for k,v in summary.items() if k!='results'},indent=2))
 except BaseException as e:persist(out/'failure.json',{'error':repr(e),'results':results,'sources':sources,'negatives':negatives});raise
if __name__=='__main__':main()
