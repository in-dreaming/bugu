#!/usr/bin/env python3
"""AFTER owner closure: two fresh consumers + six source-decoded PCM invocations.
Usage: THIS REPORT_JSON TRUSTED_ORACLE_PIN_JSON. No retry, compiler or browser.
"""
import sys
if not __debug__: raise SystemExit('Assertions required; -O/-OO forbidden.')
import json,tomllib,importlib.util,struct
from pathlib import Path

def module(name,file):
 spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
pcm=module('kit_pcm','media-update-workflow.oracles.py')
runtime=module('kit_runtime','runtime-export-v3.oracles.py')
sha,persist=pcm.sha,pcm.persist

def source(b,intent,fixtures):
 p=tomllib.loads((Path(b['project'])/'project.toml').read_text());original=tomllib.loads((Path(fixtures[b['profile']])/'project.toml').read_text())
 assert p['initial_state']==intent['initial']=='tension'
 assert [x['id'] for x in p['states']]==intent['states']
 assert [x['layers']['count'] for x in p['segments']]==intent['counts']
 assert [{'id':x['id'],'sound':x['sound'],'gainDb':x['gain_db'],'segment':x['segment']} for x in p['layers']]==intent['layers']
 assert len(p['sounds'])==16 and p['sounds']==original['sounds']
 for sound in p['sounds']:assert sha(Path(b['project'])/sound['source'])==sha(Path(fixtures[b['profile']])/sound['source'])==sound['source_import']['source_hash']
 assert [c['tick'] for c in p['cues'] if c['kind']=='exit']==(intent['cueTicks'] if b['profile']=='cue' else [3840]*4)
 assert b['intendedStateIds']==intent['route']==json.loads(Path(b['expectedRoute']).read_text())
 assert sha(Path(b['project'])/'project.toml')==b['sourceSha256']
 assert sha(Path(b['project'])/'author-spec.json')==b['policySha256']
 return {'name':b['name'],'all16UnchangedSourceHashes':True,'intendedGainMinus6':True,'initialAndCountsAndCueTicksVerified':True}

def stable(text):
 n=14695981039346656037
 for byte in text.encode(): n=((n^byte)*1099511628211)&((1<<64)-1)
 return f'{n:016x}'

def projection(entry,intent,pins):
 b=entry['build'];v=json.loads(Path(entry['output']).read_text());r=json.loads((Path(b['render'])/'report.json').read_text());route=intent['route'];source_doc=tomllib.loads((Path(b['project'])/'project.toml').read_text())
 assert v['routeMode']=='custom' and v['timing']==('exit-cue' if b['profile']=='cue' else 'ordinary')
 assert r['route_state_ids']==list(map(stable,route)) and r['initial_state_id']==stable('tension')
 edges=[next(x['id'] for x in source_doc['transitions'] if x['from']==a and x['to']==z) for a,z in zip(route,route[1:])]
 assert r['route_edge_ids']==list(map(stable,edges))
 assert len(v['occurrences'])==len(r['stages'])==len(route) and len(v['transitions'])==len(r['transitions'])==len(route)-1 and len(v['requests'])==len(r['requests'])==len(route)+1
 cumulative=0;ticks=intent['cueTicks'] if b['profile']=='cue' else [3840]*4
 for i,(occurrence,stage) in enumerate(zip(v['occurrences'],r['stages'])):
  assert occurrence['stateId']==route[i] and occurrence['nativeStateId']==stage['state_id']==stable(route[i])
  assert occurrence['entryFrame']==stage['entry_frame']==r['stages'][0]['entry_frame']+cumulative
  assert occurrence['trackCount']==stage['track_count']==intent['counts'][intent['states'].index(route[i])]
  assert occurrence['requestId']==r['requests'][i]['request_id']
  cumulative+=ticks[intent['states'].index(route[i])]*25
 for item,raw in zip(v['transitions'],r['transitions']):assert item['onsetFrame']==raw['onset_frame'] and item['overlapFrames']==raw['overlap_frames']==6000
 for item,raw in zip(v['requests'],r['requests']):
  for key,native in [('requestId','request_id'),('submittedFrame','submitted_frame'),('effectiveFrame','effective_frame'),('settledFrame','settled_frame'),('terminalObservedFrame','terminal_observed_frame')]:assert item[key]==raw[native]
 for key,file in [('sourceSha256',Path(b['project'])/'project.toml'),('policySha256',Path(b['project'])/'author-spec.json'),('reportSha256',Path(b['render'])/'report.json'),('scriptSha256',Path(b['bundle'])/'scene-script.json'),('manifestSha256',Path(b['bundle'])/'manifest.json'),('bankSha256',Path(b['bundle'])/'bank.smebank')]:assert v[key]==sha(file)
 for role in ['projectV3','runtimeV3']:assert v[role+'Sha256']==pins[role]['sha256']
 wav=(Path(b['render'])/'output.wav').read_bytes();assert v['artifactSha256']==sha(Path(b['render'])/'output.wav')==b['wavSha256'];assert v['artifactBytes']==len(wav);assert v['renderedFrames']==r['rendered_frames']==(len(wav)-44)//4;assert struct.unpack_from('<I',wav,24)[0]==48000
 for key in ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete']:assert r[key] is True
 for key in ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped']:assert r[key]==0
 return {'name':b['name'],'sourceRouteTimingRawReportProjectionAndWavBound':True}

def main():
 assert len(sys.argv)==3
 report_path=Path(sys.argv[1]);r=json.loads(report_path.read_text());pin=json.loads(Path(sys.argv[2]).read_text());assert sha(pin['path'])==pin['sha256']
 assert r['status']=='passed' and r['allOwnersAndNativeClosedAndAbsent'] and r['productionNativeInvocations']==28
 intent=r['intent'];assert intent['route']==['tension','combat','dialogue','explore'] and intent['totalNativeInvocations']==36 and len(r['builds'])==4 and len(r['runtimeExports'])==2
 root=report_path.parent/'independent-oracles';root.mkdir(mode=0o700);sources=[];results=[]
 try:
  for b in r['builds']:sources.append(source(b,intent,r['fixtures']))
  persist(root/'source-checks.json',sources)
  projections=[projection(e,intent,r['pins']) for e in r['reviews']];persist(root/'projection-checks.json',projections)
  for e in r['runtimeExports']:runtime.inspect(e['inputPath'])
  candidates=r['builds']+[json.loads((Path(e['extract'])/'replay-build.json').read_text()) for e in r['runtimeExports']]
  for b in candidates:
   output=root/(b['name']+'.json');args=pcm.arguments(pin['path'],b,intent['layers'][0],b['expectedRoute'],output);persist(root/(b['name']+'-command.json'),args)
   code=pcm.invoke(args,root/(b['name']+'.log'));assert code==0,(b['name'],code)
   value=json.loads(output.read_text());results.append({'name':b['name'],'reportSha256':sha(output),'metrics':pcm.verify(value,b)});persist(root/'progress.json',results)
  assert len(results)==6 and sha(pin['path'])==pin['sha256']
  summary={'status':'passed','sourceChecks':sources,'projectionChecks':projections,'freshConsumers':2,'independentPcmChecks':6,'ownerNativeInvocations':28,'totalNativeInvocations':36,'results':results,'oracleSha256':pin['sha256'],'scope':'Independent source-decoded stable regions and full overlaps, absolute tolerance 6e-5. No start/stop PCM, audible playback, browser, performance or Live qualification.'}
  persist(root/'summary.json',summary);persist(report_path.parent/'qualified-report.json',dict(r,independentPcmOracleRun=True,independentOracleSummary=summary))
 except BaseException as e:persist(root/'failure.json',{'error':repr(e),'sources':sources,'results':results});raise
if __name__=='__main__':main()
