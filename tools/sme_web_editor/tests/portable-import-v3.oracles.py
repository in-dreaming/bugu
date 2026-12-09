#!/usr/bin/env python3
"""Independent ZIP/tree and pinned native PCM checks for portable import reports."""
import hashlib, importlib.util, json, pathlib, sys, zipfile
here=pathlib.Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('export_oracles',here/'portable-export-v3.oracles.py');oracle=importlib.util.module_from_spec(spec);spec.loader.exec_module(oracle)
report_path=pathlib.Path(sys.argv[1]).resolve();pin=json.loads(pathlib.Path(sys.argv[2]).read_text());executable=pathlib.Path(pin['path']);assert oracle.sha(executable)==pin['sha256'] and executable.read_bytes()[:4]==b'\x7fELF'
report=json.loads(report_path.read_text());assert report['status']=='passed'
root=report_path.parent/'independent-oracles';root.mkdir(mode=0o700);positive=[];negative=[];archives=[]
try:
 for profile in ['ordinary','cue']:
  checkpoint=json.loads((report_path.parent/(profile+'-import-checkpoint.json')).read_text());src=pathlib.Path(checkpoint['source']);dst=pathlib.Path(checkpoint['destination']);source_tree=oracle.tree(src);assert oracle.tree(dst)==source_tree
  file=report_path.parent/(profile+'.zip')
  with zipfile.ZipFile(file) as z:
   assert z.testzip() is None
   manifest=json.loads(z.read('manifest.json'));expected={e['path']+('/' if e['kind']=='directory' else ''):e for e in manifest['inventory']}
   assert set(z.namelist())==set(expected)|{'manifest.json'} and len(z.namelist())==len(expected)+1
   for name,e in expected.items():
    b=z.read(name);assert len(b)==e['bytes'] and hashlib.sha256(b).hexdigest()==e['sha256']
    if name.startswith('project/') and e['kind']=='file': assert b==(src/name[8:]).read_bytes()==(dst/name[8:]).read_bytes()
   assert manifest['project']['treeSha256']==source_tree[0]
   assert manifest['savedDefaultRoute']['stateIds']!=manifest['artifact']['routeAudition']['stateIds']
   source_build=next(b for b in report['builds'] if b['name']==profile+'-source')
   assert z.read('audio/preview.wav')==(pathlib.Path(source_build['render'])/'output.wav').read_bytes()
  archives.append({'profile':profile,'zipSha256':oracle.sha(file),'exactSourceImportedTree':True,'crcAndFullInventory':True,'byteExactPreview':True,'savedDefaultSeparateFromAudition':True})
 for b in report['builds']:
  layer=next(x for x in b['expectedLayers'] if x['id']=='layer-1-bass');name=b['name'];out=root/(name+'.json');args=oracle.arguments(executable,b,layer,b['expectedRoute'],out);oracle.persist(root/(name+'-command.json'),args);code=oracle.invoke(args,root/(name+'.log'));assert code==0,(name,code);result=json.loads(out.read_text());metrics=oracle.verify(result,b);positive.append({'name':name,'metrics':metrics,'wavSha256':result['wav_sha256']});print('PASS',name,flush=True)
  if name=='ordinary-imported':
   for kind in ['sound','count']:
    wrong=dict(b);wrong_layer=dict(layer)
    if kind=='sound':wrong_layer['sound']='sound-0-harmony'
    else:wrong['expectedStateTrackCounts']=[4,4,4,4]
    neg=name+'-wrong-'+kind;out=root/(neg+'.json');args=oracle.arguments(executable,wrong,wrong_layer,b['expectedRoute'],out);oracle.persist(root/(neg+'-command.json'),args);code=oracle.invoke(args,root/(neg+'.log'));assert code!=0;result=json.loads(out.read_text());assert result['result']=='failed';negative.append({'name':neg,'error':result['error_name']})
 assert len(positive)==4 and len(negative)==2
 summary={'status':'passed','zipChecks':archives,'pcmChecks':positive,'negativeChecks':negative,'oracleSha256':pin['sha256'],'fullBoundaryPcm':False,'physicalDeviceAudio':False,'losslessOriginalOpus':False};oracle.persist(root/'summary.json',summary)
except BaseException as error:
 oracle.persist(root/'failure.json',{'error':repr(error),'positive':positive,'negative':negative,'archives':archives});raise
