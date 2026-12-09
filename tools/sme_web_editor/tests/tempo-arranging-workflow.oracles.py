#!/usr/bin/env python3
"""Bounded qualification after all HTTP owners close, in the SAME owning exec.
Usage: THIS REPORT_JSON ORACLE_PIN_JSON
Exactly 2 fresh consumers + 6 normal PCM oracles.
Never run until coordinator grants separate frozen 8-invocation slot. Stop first
failure, no retries. Existing helper imports are retained independent test tools.
"""
import hashlib,importlib.util,json,stat,sys,tomllib,zipfile
from fractions import Fraction
from pathlib import Path,PurePosixPath
sys.dont_write_bytecode=True
if not __debug__: raise SystemExit('Assertions required; -O/-OO forbidden')
def module(name,file):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(file));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
pcm=module('tempo_pcm','media-update-workflow.oracles.py')
runtime=module('tempo_runtime','runtime-export-v3.oracles.py')
sha,persist=pcm.sha,pcm.persist

def facts(bpm):
    bar={120:96000,125:92160,128:90000,144:80000,150:76800}[bpm]
    return dict(schema='bugu.sme.constant-tempo/v1',bpm=bpm,sample_rate=48000,ppq=960,meter_numerator=4,meter_denominator=4,bar_ticks=3840,loop_ticks=15360,bar_frames=bar,loop_frames=bar*4,fade_ticks=bpm*2,fade_frames=6000)
def frame(bpm,tick):
    f=Fraction(tick*48000*60,bpm*960);q,r=divmod(f.numerator,f.denominator)
    return q+int(r*2>f.denominator or (r*2==f.denominator and q%2==1))
def stable(name):
    n=14695981039346656037
    for b in name.encode():n=((n^b)*1099511628211)&((1<<64)-1)
    return f'{n:016x}'
def source_timing(p,bpm,intended_sources):
    """Independent TOML authority check, never inferred from compiled bank facts."""
    assert len(intended_sources)==16 and len({x['sound'] for x in intended_sources})==16
    f=facts(bpm)
    assert len(p['tempos'])==1 and len(p['tempo_spans'])==1
    t=p['tempos'][0];span=p['tempo_spans'][0]
    required={'ppq':960,'spans':{'first':0,'count':1},'loop_present':True,'loop_start_tick':0,'loop_end_tick':15360}
    defaults={'pickup_ticks':0,'beat_unit':'quarter_note','ramp_domain':'seconds','rounding':'nearest_ties_even','beats':{'first':0,'count':0},'bars':{'first':0,'count':0},'anchors':{'first':0,'count':0},'meters':{'first':0,'count':0},'queries':{'first':0,'count':0},'total_ticks':0,'total_frames':0}
    assert set(t)<=set(required)|set(defaults)|{'id'} and isinstance(t['id'],str) and t['id']
    for k,v in required.items():assert t[k]==v and type(t[k]) is type(v)
    for k,v in defaults.items():assert t.get(k,v)==v
    required={'end_tick':15360,'start_milli_bpm':bpm*1000,'end_milli_bpm':bpm*1000,'numerator':4,'denominator':4}
    defaults={'start_tick':0,'start_frame':0,'end_frame':0,'curve':'constant','groups':{'first':0,'count':0}}
    assert set(span)<=set(required)|set(defaults)|{'id'}
    for k,v in required.items():assert span[k]==v and type(span[k]) is int
    for k,v in defaults.items():assert span.get(k,v)==v
    for key in ['anchors','tempo_meters','beat_groups','tempo_queries','tempo_tick_frames','beats','bars']:assert not p.get(key,[])
    assert 2<=len(p['segments'])<=8 and len(p['sounds'])==16 and len(p['cues'])==2*len(p['segments'])
    for segment in p['segments']:
        assert segment['tempo']==t['id'] and segment['loop_start']==0 and segment['loop_end']==f['loop_frames']
        assert segment.get('frames',0)==0 and segment['storage']=='streaming'
        cues=[c for c in p['cues'] if c['segment']==segment['id']]
        assert len(cues)==2 and {c['kind'] for c in cues}=={'entry','exit'}
        for cue in cues:
            assert cue['tick']==(0 if cue['kind']=='entry' else 3840)
            assert cue.get('tail_frames',0)==(0 if cue['kind']=='entry' else 6000)
            assert cue.get('frame',0)==0
    for sound in p['sounds']:
        imp=sound['source_import'];assert sound['layout']=='mono' and sound['channels']==1 and sound['channel_mask']==4
        assert imp['source_rate_hz']==48000 and imp['source_layout']=='mono' and imp['source_channel_mask']==4
        assert imp['loop']=={'start':0,'end':f['loop_frames'],'play_count':0} and imp['markers']==[]
    for transition in p['transitions']:
        assert transition['fade_ticks']==f['fade_ticks'] and transition['overlap_frames']==6000
        assert transition['sync']=='authored_exit_cue' and transition['fallback']=='reject'

def projection_lengths(v,r,route):
    assert len(route)>=1
    for key,native,count in [('occurrences','stages',len(route)),('transitions','transitions',len(route)-1),('requests','requests',len(route)+1)]:
        assert len(v[key])==count and len(r[native])==count

def source(b,intent):
    project=Path(b['project']);p=tomllib.loads((project/'project.toml').read_text());policy=json.loads((project/'author-spec.json').read_text())
    source_timing(p,b['bpm'],intent['sources'])
    assert policy==dict(schema='bugu.sme.scene-author/v3',profile='bounded-directed-constant-tempo/v1',generator='bugu.sme.graph-constant-tempo-preview/v1',default_route='lowest-edge-id/v1',bpm=b['bpm'])
    assert sha(project/'project.toml')==b['sourceSha256'] and sha(project/'author-spec.json')==b['policySha256']
    assert p['initial_state']==intent['initialState'] and [x['id'] for x in p['states']]==intent['states']
    assert [{'id':x['id'],'sound':x['sound'],'gainDb':x['gain_db'],'segment':x['segment']} for x in p['layers']]==intent['editedLayers']
    assert [x['layers']['count'] for x in p['segments']]==intent['expectedStateTrackCounts'] and len(p['sounds'])==16
    provenance=json.loads((project/'source-provenance.json').read_text());assert provenance['license_scope']=='user_declarations_not_independently_verified' and len(provenance['sources'])==16
    for s,want in zip(p['sounds'],intent['sources']):
        data=(project/s['source']).read_bytes();assert s['id']==want['sound'] and s['source']==want['projectPath']
        assert hashlib.sha256(data).hexdigest()==want['sha256']==s['source_import']['source_hash'] and len(data)==want['bytes']
        declaration=next(x for x in provenance['sources'] if x['sound']==s['id']);assert declaration==dict(scene=want['scene'],stem=want['stem'],sound=want['sound'],original_path=want['capturedPath'],path=want['projectPath'],bytes=want['bytes'],sha256=want['sha256'],license=want['license'])
        import struct
        f=facts(b['bpm']);assert data[:44]==struct.pack('<4sI4s4sIHHIIHH4sI',b'RIFF',f['loop_frames']*2+36,b'WAVE',b'fmt ',16,1,1,48000,96000,2,16,b'data',f['loop_frames']*2)
        assert len(data)==44+f['loop_frames']*2
    assert [{k:x[k] for k in ['id','from','to']} for x in p['transitions']]==intent['editedEdges']
    layout=json.loads(next(x['value'] for x in p['author_metadata'] if x['id']=='bugu.canvas-layout.v1'))
    assert layout==intent['layout']
    assert len(p['states'])==len(p['segments'])==len(intent['states'])
    offset=0
    for segment,count in zip(p['segments'],intent['expectedStateTrackCounts']):
        assert segment['layers']==dict(first=offset,count=count)
        assert all(layer['segment']==segment['id'] for layer in p['layers'][offset:offset+count])
        offset+=count
    assert offset==len(p['layers'])
    for index,state in enumerate(p['states']):
        selector=next(x for x in p['selectors'] if x['id']==state['selector'])
        candidate=p['candidates'][selector['candidates']['first']]
        assert selector['kind']=='fixed' and selector['candidates']['count']==1
        assert candidate['segment']==p['segments'][index]['id']
    assert json.loads(Path(b['expectedRoute']).read_text())==b['intendedStateIds']==intent[b['mode']+'Route']
    return {'name':b['name'],'all16SourceHashesAndDeclarationsVerified':True,'policyAndGainAndRouteVerified':True}
def projection(review,pins):
    b=review['build'];v=json.loads(Path(review['output']).read_text());r=json.loads((Path(b['render'])/'report.json').read_text());route=b['intendedStateIds'];f=facts(b['bpm'])
    assert v['timing']=='constant-tempo' and v['constantTempo']==f==r['constant_tempo'] and not r['held_loop_boundary']
    assert v['routeMode']==b['mode'] and r['route_state_ids']==list(map(stable,route))
    projection_lengths(v,r,route)
    for i,(o,s) in enumerate(zip(v['occurrences'],r['stages'])):
        assert o['stateId']==route[i] and o['nativeStateId']==s['state_id']==stable(route[i])
        assert o['entryFrame']==s['entry_frame']==r['stages'][0]['entry_frame']+i*frame(b['bpm'],3840)
        assert o['trackCount']==s['track_count']==b['expectedStateTrackCounts'][review['stateOrder'].index(route[i])]
    for o,s in zip(v['transitions'],r['transitions']):assert o['onsetFrame']==s['onset_frame'] and o['overlapFrames']==s['overlap_frames']==6000
    for o,s in zip(v['requests'],r['requests']):
        for a,k in [('requestId','request_id'),('submittedFrame','submitted_frame'),('effectiveFrame','effective_frame'),('settledFrame','settled_frame'),('terminalObservedFrame','terminal_observed_frame')]:assert o[a]==s[k]
    for key,file in [('sourceSha256',Path(b['project'])/'project.toml'),('policySha256',Path(b['project'])/'author-spec.json'),('reportSha256',Path(b['render'])/'report.json'),('scriptSha256',Path(b['bundle'])/'scene-script.json'),('manifestSha256',Path(b['bundle'])/'manifest.json'),('bankSha256',Path(b['bundle'])/'bank.smebank')]:assert v[key]==sha(file)
    for role in ['projectV3','runtimeV3']:assert v[role+'Sha256']==pins[role]['sha256']
    assert v['artifactSha256']==sha(Path(b['render'])/'output.wav')==b['wavSha256']
    assert v['renderedFrames']==r['rendered_frames'] and v['artifactBytes']==(Path(b['render'])/'output.wav').stat().st_size
    return {'name':b['name'],'exactRationalTimelineAndRawBindingsVerified':True,'quality':review['quality']}
def portable(profile):
    p=Path(profile['portable']);assert sha(p)==profile['portableExport']['sha256'] and p.stat().st_size==profile['portableExport']['bytes']
    with zipfile.ZipFile(p) as z:
        assert z.testzip() is None
        names=z.namelist();assert len(names)==len(set(names)) and len(names)<=200 and sum(i.file_size for i in z.infolist())<32*1024*1024
        m=json.loads(z.read('manifest.json'));assert m['schema']=='bugu.sme.portable-project/v1'
        inv={x['path']:x for x in m['inventory']};assert len(inv)==len(m['inventory']) and set(inv)=={n.rstrip('/') for n in names if n!='manifest.json'}
        imported=Path(profile['importedProject']);project_files=set()
        for info in z.infolist():
            q=PurePosixPath(info.filename);assert not q.is_absolute() and '..' not in q.parts and '\\' not in info.filename
            assert stat.S_IFMT(info.external_attr>>16) in (0,stat.S_IFDIR,stat.S_IFREG)
            data=z.read(info.filename)
            if info.filename!='manifest.json':
                row=inv[info.filename.rstrip('/')];assert row['bytes']==len(data) and row['sha256']==hashlib.sha256(data).hexdigest() and row['kind']==('directory' if info.is_dir() else 'file')
            if info.filename.startswith('project/') and not info.is_dir():
                rel=info.filename[len('project/'):];assert (imported/rel).read_bytes()==data;project_files.add(rel)
        assert project_files=={str(x.relative_to(imported)) for x in imported.rglob('*') if x.is_file()}
    return {'bpm':profile['bpm'],'completePortableInventoryAndImportedProjectBytesVerified':True}
def main():
    assert len(sys.argv)==3
    report_path=Path(sys.argv[1]);r=json.loads(report_path.read_text());pin=json.loads(Path(sys.argv[2]).read_text())
    assert r['status']=='passed' and r['allOwnersAndNativeClosedAndAbsent'] and r['productionNativeInvocations']==61
    assert sha(pin['path'])==pin['sha256'] and Path(pin['path']).read_bytes()[:4]==b'\x7fELF'
    assert len(r['builds'])==4 and len(r['runtimeExports'])==2
    root=report_path.parent/'tempo-arranging-independent';root.mkdir(mode=0o700);results=[]
    selections={x['bpm']:x for x in r['intentions']['selections']};assert set(selections)=={128,150}
    frozen=json.loads((report_path.parent/'source-freeze.json').read_text())
    assert sha(report_path.parent/'test-intentions.json')==frozen['intentionsSha256']
    assert json.loads((report_path.parent/'test-intentions.json').read_text())==r['intentions']
    helpers=[Path(__file__),Path(__file__).with_name('media-update-workflow.oracles.py'),Path(__file__).with_name('runtime-export-v3.oracles.py'),Path(__file__).with_name('portable-export-v3.oracles.py')]
    helper_hashes={str(x):sha(x) for x in helpers}
    for file,digest in frozen['oracleHelpers'].items():assert sha(file)==digest
    persist(root/'execution-freeze.json',{'reportSha256':sha(report_path),'oracle':pin,'helpers':helper_hashes,'expectedNativeInvocations':8,'regularPcmChecks':6,'freshConsumers':2,'automaticRetries':0,'heldBoundaryChecks':0})
    try:
        sources=[source(b,selections[b['bpm']]) for b in r['builds']]
        projections=[projection(dict(x,stateOrder=selections[x['build']['bpm']]['states']),r['pins']) for x in r['reviews']]
        archives=[portable(x) for x in r['profiles']]
        persist(root/'bindings.json',{'sources':sources,'projections':projections,'portable':archives})
        for e in r['runtimeExports']:runtime.inspect(e['inputPath'])
        candidates=r['builds']+[json.loads((Path(e['extract'])/'replay-build.json').read_text()) for e in r['runtimeExports']]
        for b in candidates:
            intent=selections[b['bpm']];out=root/(b['name']+'-pcm.json')
            # Select the deliberately gain-edited retained bass layer. Source TOML
            # independently checks EVERY layer, topology and authored layout above.
            layer=next(x for x in intent['editedLayers'] if x['id']=='arranged-bass')
            args=pcm.arguments(pin['path'],b,layer,b['expectedRoute'],out)+['--expected-bpm',str(b['bpm'])]
            persist(out.with_suffix('.command.json'),args);assert pcm.invoke(args,out.with_suffix('.log'))==0
            e=json.loads(out.read_text());assert e['constant_tempo']==facts(b['bpm']) and not e['held_loop_boundary_pcm_verified']
            assert e['graph_state_count']==len(intent['states']);metrics=pcm.verify(e,b)
            results.append({'name':b['name'],'metrics':metrics,'quality':e['quality_sources'],'reportSha256':sha(out)})
            persist(root/'progress.json',results)
        assert len(results)==6 and sha(pin['path'])==pin['sha256']
        assert {str(x):sha(x) for x in helpers}==helper_hashes
        summary={'status':'passed','regularPcmChecks':6,'freshConsumers':2,'newNativeInvocations':8,'totalWorkflowNativeInvocations':69,'results':results,'limitations':['Native PCM oracle independently decodes Opus reference, not lossless equality against original WAV. Source-to-Opus differences are retained non-gating data.','Stable regions and full transition overlaps compared at 6e-5 tolerance. Startup, stop/shutdown boundaries and held-loop-wrap are excluded.','No browser, device listening, performance or musical-quality qualification. Source licenses are user declarations, not independently authenticated.']}
        persist(root/'summary.json',summary);persist(report_path.parent/'qualified-report.json',dict(r,independentPcmOracleRun=True,heldBoundaryProofRun=False,qualification=summary))
    except BaseException as e:persist(root/'failure.json',{'error':repr(e),'results':results});raise
if __name__=='__main__':main()
