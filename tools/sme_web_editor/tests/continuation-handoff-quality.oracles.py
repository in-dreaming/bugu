#!/usr/bin/env python3
"""Independent native JSON reference: Python integers retain every u64 bit.
No production parser import, no fabricated native measurements, no PCM claims.
"""
import hashlib,json,sys
from pathlib import Path

def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()
def stable(s):
    h=14695981039346656037
    for b in s.encode():h=((h^b)*1099511628211)&((1<<64)-1)
    return f'{h:016x}'
def stage(q,kind):
    unavailable={'state':'unavailable','value':None}
    if q is None:return dict(available=False,stage=kind,verdict=None,samplePeakDbfs=unavailable,truePeakDbtp=unavailable,rms=unavailable,dc=unavailable,lufs=unavailable,loop=dict(state='unavailable',start=None,end=None,seamExcess=None,slopeExcess=None,dcDifference=None),completedMeasurements=0,warnings=0,failures=0)
    bits=q['completed_measurements'];c=q['channel'][0]
    def metric(bit,value,state='measured'):
        state=state if bits&bit else 'unavailable'
        return dict(state=state,value=value if state=='measured' else None)
    peak='silence' if q['peak_silence'] else 'measured'
    loopstate=c['loop']['state'] if bits&32 else 'unavailable'
    return dict(available=True,stage=kind,verdict=q['verdict'],completedMeasurements=bits,warnings=q['warnings'],failures=q['failures'],samplePeakDbfs=metric(1,q['sample_peak_dbfs'],peak),truePeakDbtp=metric(2,q['true_peak_dbtp'],peak),rms=metric(4,q['rms']),dc=metric(16,c['dc']),lufs=metric(8,q['integrated_lufs'],q['loudness_state']),loop=dict(state=loopstate,start=q['loop']['start'] if q['loop_present'] else None,end=q['loop']['end'] if q['loop_present'] else None,seamExcess=c['loop']['seam_excess'] if loopstate=='measured' else None,slopeExcess=c['loop']['slope_excess'] if loopstate=='measured' else None,dcDifference=c['loop']['dc_difference'] if loopstate=='measured' else None))

i=json.loads(Path(sys.argv[1]).read_text());q=i['operation']['buildQuality'];s=i['session'];d=s['draft'];a=s['artifact'];raw=json.loads(Path(i['raw']).read_text());bank=Path(i['bank']).read_bytes();project=Path(i['project'])
ledger=project/'media-source-ledger.json';assert q['ledgerSha256']==(sha(ledger) if ledger.exists() else None)
bundle=Path(i['build']['bundle']);digest=hashlib.sha256()
def walk(folder):
    for item in sorted(folder.iterdir(),key=lambda p:p.name):
        assert not item.is_symlink();digest.update((json.dumps([str(item.relative_to(bundle)),'directory' if item.is_dir() else 'file'],separators=(',',':'))+'\n').encode())
        if item.is_dir():walk(item)
        else:digest.update(sha(item).encode())
walk(bundle);assert q['bundleSha256']==digest.hexdigest()
# Bank and source generations are separately bound; fresh uploads may legitimately both equal 1.
assert raw['generation']==1 and d['generation']==1, 'Frozen fresh-upload journey expectations'
assert q['bankGeneration']==raw['generation'] and q['sourceGeneration']==d['generation']
assert q['schema']=='bugu.sme.build-quality/v1'
for key,expected in dict(sessionId=s['id'],revision=s['revision'],sourceSha256=d['draft_sha256'],policySha256=d['policy_sha256'],authoritySha256=d['authority_sha256'],artifactId=a['id'],artifactSha256=a['sha256'],routeBindingSha256=a['routeAudition']['routeBindingSha256'],rawReportSha256=sha(i['raw']),bankSha256=sha(i['bank']),bankBytes=len(bank),profileId=f"{raw['profile_id']:016x}",inspectorSha256=i['pins']['author']['sha256'],scope='stored_provenance_checked',mediaValidated=False,runtimePreviewed=False,storedMediaProvenanceChecked=True,profileBudget=raw['profile_budget']).items():assert q[key]==expected,(key,q.get(key),expected)
assert raw['storage_decisions'] is None and raw['canonical_source_sha256'] is None
assert raw['bank_validated'] is True and raw['media_validated'] is False and raw['runtime_previewed'] is False and raw['stored_media_provenance_checked'] is True
assert bank==Path(i['build']['bundle'],'bank.smebank').read_bytes()
zeroed=bank[:64]+bytes(32)+bank[96:];content=hashlib.sha256(zeroed).hexdigest();assert bank[64:96].hex()==q['bankContentHash']==raw['bank_content_hash']==content
rows={f"{x['sound_id']:016x}":x for x in raw['sounds']};assert len(rows)==len(q['sounds'])==16
assert any(x['sound_id']>2**53 for x in raw['sounds'])
provenance=json.loads((project/'source-provenance-v3.json').read_text());sources={x['sound']:x for x in provenance['sources']};assert len(sources)==16
seen=set();stages=[]
for out in q['sounds']:
    assert out['sourceQuality']=='not_reported'
    identity=stable(out['soundId']);assert out['nativeSoundId']==identity and identity not in seen;seen.add(identity);r=rows[identity];src=sources[out['soundId']]
    assert out['relativePath']==src['path'] and out['sourceBytes']==src['bytes'] and out['sourceSha256']==src['sha256']==sha(project/src['path'])
    assignments=[dict(stateId=st['id'],stateName=st['name'],segmentId=st['segment_id'],layerId=l['id'],layerName=l['name'],gainDb=l['gain_db']) for st in d['states'] for l in st['layers'] if l['sound_id']==out['soundId']]
    assert out['assignments']==assignments
    for k,v in dict(storage=r['storage'],authoredStorageDecision=None,frames=r['frames'],channels=r['channels'],normalizedSha256=r['normalized_sha256'],mediaSha256=r['media_sha256'],blobBytes=r['blob_bytes'],chunkCount=r['chunk_count'],seekEntryCount=r['seek_entry_count'],codec=dict(kind=r['codec']['kind'],version=r['codec']['version'],preSkip=r['codec']['pre_skip'],endTrim=r['codec']['end_trim'])).items():assert out[k]==v,(out['soundId'],k)
    im=r['import'];assert out['import']==dict(available=True,sourceSampleRate=im['source_sample_rate'],targetSampleRate=im['target_sample_rate'],srcAlgorithm=im['src_algorithm'],srcVersion=im['src_version'],bypass=bool(im['bypass']),verdict=im['verdict'])
    for field,key,kind in [('normalized','quality','normalized'),('encoded','encoded_quality','decoded_encoded')]:
        assert out[field]==stage(r[key],kind),(out['soundId'],field,out[field],stage(r[key],kind));stages.append(out[field])
assert q['summary']==dict(sources=16,assignedSources=15,unassignedSources=1,warningStages=sum(x['verdict']=='warn' for x in stages),failureStages=sum(x['verdict']=='fail' for x in stages),unavailableStages=sum(not x['available'] for x in stages))
assert sum(x['chunkCount'] for x in q['sounds'])==raw['table_counts']['chunks']
assert sum(x['seekEntryCount'] for x in q['sounds'])==raw['table_counts']['seeks']
assert raw['table_counts']['codecs']==16
result=dict(status='passed',exactU64Ids=16,sourceCount=16,assignedSources=15,unassignedSources=1,storedStagesCompared=32,bankGeneration=raw['generation'],sourceGeneration=d['generation'],nativeReport= i['raw'],sourceUnchanged=True,measurementClaim='Stored native provenance only; no new media scan, runtime/device claim or PCM oracle.')
Path(sys.argv[1]).with_name(Path(sys.argv[1]).stem+'-verified.json').write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result))
