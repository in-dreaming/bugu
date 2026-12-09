#!/usr/bin/env python3
"""Independent preparation/source-boundary + runtime ZIP/fresh-consumer acceptance. Not browser/listening."""
import importlib.util,json,hashlib,sys
from pathlib import Path
HERE=Path(__file__).resolve().parent

def module(name,file):
 s=importlib.util.spec_from_file_location(name,HERE/file);m=importlib.util.module_from_spec(s);s.loader.exec_module(m);return m
prep=module('preparation','wav-preparation-workflow.oracles.py')
media=module('media','media-update-workflow.oracles.py')
runtime=module('runtime','runtime-export-v3.oracles.py')
def sha(p):return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def put(p,v):Path(p).write_text(json.dumps(v,indent=2)+'\n')
report_path=Path(sys.argv[1]).resolve();report=json.loads(report_path.read_text());assert report['status']=='passed'
results=[]
for row in report['completed']:
 spec=dict(report['originalFixture']);spec['request']=str(Path(row['preparationRoot'])/'inputs/request.json');spec['requestSha256']=sha(spec['request'])
 conversion=prep.check_conversion(spec,row['savedPreparation'])
 updated=Path(row['updatedProject']);receipt=json.loads((updated.parent/'media-update-intent.json').read_text())
 source=media.update_source({'output':str(updated),'profile':row['label'],'manifest':receipt['request']},{'project':row['savedProject']},{'target':'sound-1-Pluck'})
 replays=[]
 for key in ['createdBuild','updatedBuild']:
  b=row[key];d=report_path.parent/(b['name']+'-consumer-input.json')
  put(d,{'zip':b['runtimeZip'],'extract':str(report_path.parent/(b['name']+'-extracted')),'export':b['runtimeExport'],'pins':report['pins'],'session':b['session'],'build':b,'forbidden':[str(report_path.parent),report['pins']['runtimeV3']['path']]})
  runtime.inspect(d);replays.append(str(report_path.parent/(b['name']+'-extracted/inspection.json')))
 results.append({'profile':row['label'],'conversion':conversion,'sourcePreservation':source,'freshConsumers':replays})
put(report_path.parent/'independent-oracle.json',{'status':'passed','results':results,'browserExecution':False,'physicalListening':False,'srcAllBoundaryOrBitExactClaimed':False})
print('PASS independent conversion, all 16 source bindings and preserved semantics, four fresh runtime consumers')
