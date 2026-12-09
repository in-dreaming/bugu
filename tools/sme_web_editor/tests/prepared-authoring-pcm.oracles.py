#!/usr/bin/env python3
"""Additive independent native source-to-render PCM proof. Freeze before oracle execution."""
import hashlib,importlib.util,json,sys
from pathlib import Path
HERE=Path(__file__).resolve().parent
s=importlib.util.spec_from_file_location('stem_oracle',HERE/'stem-reuse-v3.oracles.py');base=importlib.util.module_from_spec(s);s.loader.exec_module(base)
report_path=Path(sys.argv[1]).resolve();report=json.loads(report_path.read_text());pin=json.loads(Path(sys.argv[2]).read_text());root=Path(sys.argv[3]).resolve();root.mkdir(mode=0o700)
assert report['status']=='passed';assert base.sha(pin['path'])==pin['sha256'];assert Path(pin['path']).read_bytes()[:4]==b'\x7fELF'
states=['Harbor','Dunes','Canopy','Ember'];route=states*2+[states[0]]
layers=[{'id':'layer-0-Pad','segment':'segment-0-Harbor','sound':'sound-0-Pad','gainDb':-6},{'id':'layer-1-Pluck','segment':'segment-0-Harbor','sound':'sound-1-Pluck','gainDb':0}]
base.persist(root/'expected-route.json',route)
base.persist(root/'freeze.json',{'intentions':{'route':route,'layers':layers,'counts':[4,4,4,4],'cueTicks':[3840]*4},'oraclePin':pin,'reportSha256':base.sha(report_path),'harnessSha256':base.sha(__file__),'helperSha256':base.sha(HERE/'stem-reuse-v3.oracles.py'),'createdBeforeOracleExecution':True})
results=[]
for item in report['completed']:
 for key in ['createdBuild','updatedBuild']:
  source=item[key];session=source['session'];draft=session['draft']
  b={**source,'project':str(Path(source['bundle']).parent/'input-project'),'expectedRoute':str(root/'expected-route.json'),'intendedStateIds':route,'expectedStateTrackCounts':[4]*4,'wavSha256':session['artifact']['sha256'],'sourceSha256':draft['draft_sha256'],'policySha256':draft['policy_sha256']}
  if item['label']=='cue':b['expectedExitTicks']=[3840]*4
  for i,layer in enumerate(layers):
   name=source['name']+'-layer-'+str(i);output=root/(name+'.json');args=base.arguments(pin['path'],b,layer,output);base.persist(root/(name+'-command.json'),args)
   process=base.invoke(args,root/(name+'.log'));assert process['exitCode']==0
   e=json.loads(output.read_text());base.verify_pcm(e,b);results.append({'name':name,'metrics':e['metrics'],'process':process,'reportSha256':base.sha(output)})
assert base.sha(pin['path'])==pin['sha256']
base.persist(root/'report.json',{'status':'passed','checks':results,'absoluteTolerance':6e-5,'fullOverlapCompared':True,'allBoundaryClaimed':False,'losslessClaimed':False,'browserExecution':False})
print('PASS eight independent source-to-render PCM checks; stable regions and full overlaps, zero mismatches')
