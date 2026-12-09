#!/usr/bin/env python3
"""Independent read-only source/TOML/provenance mapping + actual rendered PCM inspection.
Does not recompute the mix, timing or codec algorithm. Zero native invocations.
"""
import hashlib,json,struct,sys,tomllib
from pathlib import Path
assert __debug__
sha=lambda p:hashlib.sha256(Path(p).read_bytes()).hexdigest()
rpath=Path(sys.argv[1]);r=json.loads(rpath.read_text());assert r['status']=='passed' and r['allOwnersClosed']
assert sha(rpath.with_name('intentions.json'))==r['intentionsSha256']
intents=json.loads(rpath.with_name('intentions.json').read_text());results=[]
for record,intent in zip(r['profiles'],intents,strict=True):
 assert record['name']==intent['name'];project=Path(record['project']);p=tomllib.loads((project/'project.toml').read_text());provenance=json.loads((project/'source-provenance.json').read_text())
 assert sha(project/'project.toml')==record['sourceSha256'];assert len(p['sounds'])==len(p['layers'])==len(provenance['sources'])==16
 assert [x['id'] for x in p['states']]==intent['sceneNames'];assert [x['layers']['count'] for x in p['segments']]==[4,4,4,4]
 for i,index in enumerate(intent['mapping']):
  source=intent['originals'][index];stem=intent['stemNames'][i%4];sound=p['sounds'][i];layer=p['layers'][i];copied=project/sound['source']
  assert sound['id']==f'sound-{i}-{stem}' and layer['sound']==sound['id'];assert layer['gain_db']==0
  assert copied.read_bytes()==Path(source['file']).read_bytes() and sha(copied)==source['sha256'];assert provenance['sources'][i]['license']==source['license'];assert provenance['sources'][i]['sha256']==source['sha256']
 b=Path(record['wavFile']).read_bytes();assert sha(record['wavFile'])==record['wavSha256'];assert b[:4]==b'RIFF' and b[8:12]==b'WAVE';pos=12;fmt=data=None
 while pos+8<=len(b):
  kind=b[pos:pos+4];size=struct.unpack_from('<I',b,pos+4)[0];assert pos+8+size<=len(b)
  if kind==b'fmt ':fmt=b[pos+8:pos+8+size]
  if kind==b'data':assert data is None;data=b[pos+8:pos+8+size]
  pos+=8+size+(size&1)
 assert fmt is not None and data is not None;codec,channels,rate=struct.unpack_from('<HHI',fmt);bits=struct.unpack_from('<H',fmt,14)[0]
 assert rate==48000 and channels==2 and ((codec==3 and bits==32)or(codec==1 and bits==16))
 samples=[v[0] for v in struct.iter_unpack('<f' if codec==3 else '<h',data)];peak=max(abs(v) for v in samples);assert peak>0
 results.append({'name':intent['name'],'sourceMappingsVerified':16,'licenseDeclarationsVerified':16,'renderedFrames':len(samples)//2,'nonzeroRenderedSamples':sum(v!=0 for v in samples),'peak':peak,'independentMixingVerified':False})
output=rpath.with_name('source-pcm-inspection.json');output.write_text(json.dumps({'status':'passed','nativeInvocations':0,'reportSha256':sha(rpath),'checks':results},indent=2)+'\n');print('PASS four independent source/provenance mappings and actual nonzero rendered PCM inspection; no mix oracle claim.')
