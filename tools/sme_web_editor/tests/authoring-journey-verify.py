#!/usr/bin/env python3
"""Independent disk-only verification of actual browser downloads against frozen intent.
Usage: KIND WORK_ROOT QUALITY_DOWNLOAD RUNTIME_ZIP FRESH_OUTPUT_ROOT
Does not contact the editor, drive UI, or derive intended edits from outputs.
"""
import hashlib,importlib.util,json,sys
from pathlib import Path
HERE=Path(__file__).resolve().parent
BASE=HERE.parents[2].parent/'browser-journey-evidence'
def read(p):return json.loads(Path(p).read_text())
def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def save(p,j):
 with Path(p).open('x') as f:json.dump(j,f,indent=2);f.write('\n')
def load(name,file):
 spec=importlib.util.spec_from_file_location(name,HERE/file);m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
runtime=load('runtime_oracle','runtime-export-v3.oracles.py');pcm=runtime.base
kind,work,qdownload,zdownload,output=sys.argv[1:];assert kind in ('ordinary','cue')
work,output=Path(work).resolve(),Path(output).resolve();output.mkdir(mode=0o700)
intentfile=BASE/'test-intentions.json';assert sha(intentfile)=='e20aa91fe804cfd332265b5f6d8ad92d84643a712ca7b6cccd7e466e0b6b6cc0'
intent=read(intentfile)[kind];pins=read(BASE.parent/'replay-inputs/relocated-pins.json')['executables'];oracle=read(BASE.parent/'replay-inputs/relocated-oracle-pin.json')
try:
 ops=[(p.parent,read(p)) for p in (work/'operations').glob('*/operation.json')]
 builds=[(p,o) for p,o in ops if o['kind']=='build'];assert len(builds)==1,'Exactly one Build expected per profile'
 bd,buildop=builds[0];assert buildop['status']=='succeeded' and buildop['receiptStatus']=='persisted'
 quality=sorted([(p,o) for p,o in ops if o.get('buildQuality') and (p/'quality-review.json').read_bytes()==Path(qdownload).read_bytes()],key=lambda pair:str(pair[0]));assert quality,'No persisted quality receipt matches downloaded bytes'
 exports=sorted([(p,o) for p,o in ops if o.get('runtimeExport',{}).get('sha256')==sha(zdownload)],key=lambda pair:str(pair[0]));assert exports,'No persisted export receipt matches downloaded ZIP'
 qd,qop=quality[0];ed,eop=exports[0]
 session=qop['session'];draft=session['draft'];artifact=session['artifact']
 def binding(s):return dict(sessionId=s['id'],revision=s['revision'],draft=s['draft'],artifact=s['artifact'])
 expected_binding=binding(buildop['session']);assert binding(session)==expected_binding
 for directory,op in quality+exports:
  assert op['status']=='succeeded' and op['receiptStatus']=='persisted'
  assert op['id']==directory.name
  assert binding(op['session'])==expected_binding,'Content-identical download has conflicting Build/session/revision/source/route binding'
 for directory,op in quality:
  assert op['kind']=='inspect-build' and op['buildQuality']==read(qdownload)
 for directory,op in exports:
  assert op['kind']=='runtime-export'
  e=op['runtimeExport']
  assert (directory/'runtime-bundle.zip').read_bytes()==Path(zdownload).read_bytes()
  assert e['bytes']==Path(zdownload).stat().st_size
  assert (e['revision'],e['sourceSha256'],e['artifactId'],e['routeBindingSha256'])==(session['revision'],draft['draft_sha256'],artifact['id'],artifact['routeAudition']['routeBindingSha256'])
  assert {k:v for k,v in e.items() if k not in ('id','url')}=={k:v for k,v in eop['runtimeExport'].items() if k not in ('id','url')},'Conflicting export metadata'
 receipt_matches=dict(qualityMatches=len(quality),exportMatches=len(exports),selectedQualityOperation=qop['id'],selectedExportOperation=eop['id'],selection='lexicographic operation directory',qualityOperations=[o['id'] for p,o in quality],exportOperations=[o['id'] for p,o in exports],allBoundToBuild=buildop['id'])
 save(output/'matching-receipts.json',receipt_matches)
 assert artifact==buildop['artifact']==eop['session']['artifact']
 assert [s['id'] for s in draft['states']]==intent['states']
 actual=[dict(id=l['id'],sound=l['sound_id'],gainDb=l['gain_db'],segment=s['segment_id']) for s in draft['states'] for l in s['layers']]
 assert actual==intent['expectedLayers'];assert [len(s['layers']) for s in draft['states']]==intent['expectedStateTrackCounts']
 assert artifact['routeAudition']['mode']=='custom';assert artifact['routeAudition']['stateIds']==intent['customRoute']
 route=output/'expected-route.json';save(route,intent['customRoute'])
 restart=read(work/'sessions'/f"{session['id']}.restart.json");project=Path(restart['project']['path'])
 if kind=='ordinary':
  for src in intent['sources']:assert sha(src['file'])==src['sha256']==sha(project/src['projectPath'])
 else:assert sha(intent['input'])==intent['inputSha256']
 b=dict(name=kind+'-custom',mode='custom',project=str(bd/'input-project'),bundle=str(bd/'bundle'),render=str(bd/'render'),expectedRoute=str(route),intendedStateIds=intent['customRoute'],expectedExitTicks=intent['expectedExitTicks'],expectedStateTrackCounts=intent['expectedStateTrackCounts'],expectedLayers=intent['expectedLayers'],sourceSha256=draft['draft_sha256'],policySha256=draft['policy_sha256'],wavSha256=artifact['sha256'],routeAudition=artifact['routeAudition'])
 save(output/'build-bindings.json',b)
 qinput=dict(operation=qop,session=session,raw=str(qd/'inspect-bank.stdout.log'),bank=str(qd/'bank.smebank'),project=str(project),build=b,pins=pins)
 save(output/'quality-input.json',qinput)
 code,proc=runtime.invoke(['python3',str(HERE/'build-quality-v3.oracles.py'),str(output/'quality-input.json')],output/'quality-oracle.log');assert code==0
 extracted=output/'extracted'
 einput=dict(name=b['name'],zip=str(Path(zdownload).resolve()),extract=str(extracted),sourceProject=str(project),build=b,session=session,export=eop['runtimeExport'],pins=pins,forbidden=[str(work),str(BASE),pins['projectV3']['path']])
 save(output/'runtime-export-input.json',einput)
 # Exactly one genuine extracted consumer replay per invocation.
 runtime.inspect(output/'runtime-export-input.json')
 assert sha(oracle['path'])==oracle['sha256'] and Path(oracle['path']).read_bytes()[:4]==b'\x7fELF'
 layer=next(x for x in intent['expectedLayers'] if x['id']==intent['gainLayer']);results=[]
 for candidate in (b,read(extracted/'replay-build.json')):
  name=candidate['name'];result=output/(name+'-pcm.json');args=pcm.arguments(oracle['path'],candidate,layer,route,result);save(output/(name+'-command.json'),args)
  code,proc=runtime.invoke(args,output/(name+'-pcm.log'));assert code==0
  metrics=pcm.verify(read(result),candidate);results.append(dict(name=name,report=str(result),sha256=sha(result),metrics=metrics,process=proc))
 assert sha(oracle['path'])==oracle['sha256']
 save(output/'summary.json',dict(status='passed',kind=kind,receiptMatches=receipt_matches,intentionsSha256=sha(intentfile),qualityDownloadedBytesIdentical=True,qualityDownloadSha256=sha(qdownload),runtimeZipSha256=sha(zdownload),nativeConsumerReplays=1,independentPcmChecks=2,results=results,fullBoundaryPcmClaim=False,deviceAudioClaim=False))
 print('PASS browser download, frozen edits/route, quality, ZIP consumer, and two PCM checks: '+kind)
except BaseException as e:
 save(output/'failure.json',dict(error=repr(e)));raise
