#!/usr/bin/env python3
"""Independent source/PCM proof, AFTER all main processes stop.
Usage: media-update-workflow.oracles.py REPORT_JSON ORACLE_PIN_JSON
Stable PCM tolerance 6e-5, including overlaps; not bit-exact or device proof.
"""
import hashlib,json,os,signal,subprocess,sys,tomllib,struct,zipfile
from pathlib import Path
def sha(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def persist(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n")


def invoke(args, log_path):
    with log_path.open("x") as log:
        process = subprocess.Popen(args, stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            code = process.wait(timeout=300)
        except subprocess.TimeoutExpired:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=5)
            raise
        finally:
            def absent(pid):
                try:
                    os.kill(pid, 0)
                    return False
                except ProcessLookupError:
                    return True
            custody = {"pid": process.pid, "exitCode": process.returncode,
                       "pidAbsent": absent(process.pid), "groupAbsent": absent(-process.pid)}
            persist(log_path.with_suffix(".custody.json"), custody)
            assert custody["pidAbsent"] and custody["groupAbsent"], custody
        return code


def arguments(executable, build, layer, route, output):
    args = [str(executable), "--bundle", build["bundle"], "--project", build["project"],
            "--output-dir", build["render"], "--report", str(output),
            "--expected-route", str(route), "--expected-layer", layer["id"],
            "--expected-gain-db", str(layer["gainDb"]), "--expected-segment", layer["segment"],
            "--expected-sound", layer["sound"], "--expected-state-track-counts",
            ",".join(map(str, build["expectedStateTrackCounts"]))]
    if build.get("expectedExitTicks"):
        # This argument is in bank STATE order, never route order.
        args += ["--expected-exit-ticks", ",".join(map(str, build["expectedExitTicks"]))]
    return args


def verify(e, b):
    assert e["result"] == "passed", e
    assert e["wav_sha256"] == b["wavSha256"]
    assert e["project_sha256"] == b["sourceSha256"]
    assert e["policy_sha256"] == b["policySha256"]
    assert e["script_sha256"] == b["routeAudition"]["scriptSha256"]
    assert e["expected_route_sha256"] == sha(b["expectedRoute"])
    assert e["expected_route_author_ids"] == b["intendedStateIds"]
    for key in ["explicit_expected_route_verified", "expected_layer_gain_verified",
                "expected_layer_membership_verified", "expected_state_track_counts_verified",
                "source_hashes_verified_against_manifest_and_project", "source_normalized_pcm_hashes_verified",
                "author_sound_paths_verified", "all_sixteen_original_sources_decoded",
                "all_sixteen_bank_sources_decoded", "complete_quality_reports_verified",
                "quality_records_verified", "independent_decoded_pcm_quality_hashes_verified",
                "complete_five_file_bundle_inventory_verified", "complete_seven_file_output_inventory_verified",
                "output_artifact_hashes_verified", "fixed_media_profiles_verified", "full_overlap_pcm_compared"]:
        assert e[key] is True, key
    assert e["quality_reports_verified"] == 32 and len(e["quality_sources"]) == 16
    assert e["pcm_abs_tolerance"] == 6e-5
    for key in ["full_boundary_pcm_compared", "lossless_original_pcm_equality_proven",
                "quality_measurements_independently_recomputed", "predicted_from_runtime_mixer",
                "waveform_fitted_alignment_or_gain"]:
        assert e[key] is False, key
    m = e["metrics"]
    assert m["mismatched_samples"] == 0 and m["max_abs_error"] <= 6e-5
    assert m["compared_samples"] > 0
    assert m["stable_regions_compared"] + m["empty_stable_regions"] == len(b["intendedStateIds"])
    assert m["overlap_frames_compared"] == (len(b["intendedStateIds"]) - 1) * 6000
    assert m["overlap_samples_compared"] == (len(b["intendedStateIds"]) - 1) * 12000
    assert m["excluded_stop_and_shutdown_frames"] > 0
    assert e["expected_exit_ticks_verified"] == bool(b.get("expectedExitTicks"))
    assert e["actual_stage_count"] == len(b["intendedStateIds"])
    assert e["actual_edge_count"] == len(b["intendedStateIds"]) - 1
    assert e["actual_action_count"] == len(b["intendedStateIds"]) + 1
    return m


def source(build, intent, fixtures, updates):
    root=Path(build['project']);p=tomllib.loads((root/'project.toml').read_text())
    assert sha(root/'project.toml')==build['sourceSha256']
    assert [x['id'] for x in p['states']]==intent['states']
    assert [{'id':x['id'],'sound':x['sound'],'gainDb':x['gain_db'],'segment':x['segment']} for x in p['layers']]==intent['layers']
    assert [x['layers']['count'] for x in p['segments']]==intent['counts']
    edges=[{'id':f'edge-{i}-{st}','from':st,'to':intent['states'][(i+1)%4]} for i,st in enumerate(intent['states'])]+intent['baseExtraEdges']+[intent['newEdge']]
    assert [{k:e[k] for k in ['id','from','to']} for e in p['transitions']]==edges
    assert [c['tick'] for c in p['cues'] if c['kind']=='exit']==(intent['cueTicks'] if build['profile']=='cue' else [3840]*4)
    layout=json.loads(next(x['value'] for x in p['author_metadata'] if x['id']=='bugu.canvas-layout.v1'))
    expected=intent['continuedLayout'] if build['name'] in ['cue-edit-audition','cue-saved-build'] else intent['layout']
    assert layout=={'schema':'bugu.sme.canvas-layout/v1','positions':[expected]}
    assert len(p['sounds'])==16
    original=Path(fixtures[build['profile']]);base=tomllib.loads((original/'project.toml').read_text())
    changed=not build['name'].endswith('-before')
    for sound,old in zip(p['sounds'],base['sounds']):
        assert sound['id']==old['id'] and sound['source']==old['source']
        expected=Path(fixtures['replacement']) if changed and sound['id']==intent['target'] else original/old['source']
        assert (root/sound['source']).read_bytes()==expected.read_bytes()
        assert sound['source_import']['source_hash']==sha(expected)
        assert sound['source_import']['source_rate_hz']==48000
        if sound['id']!=intent['target']: assert sound==old
    if changed:
        initial=next(u for u in updates if u['profile']==build['profile']);assert (root/'media-source-ledger.json').read_bytes()==(Path(initial['output'])/'media-source-ledger.json').read_bytes(),'Current declaration changed across continuation'
    return {'name':build['name'],'all16SourceBytesChecked':True,'changedTargetBound':changed,'allAuthoredLayersEdgesCueLayoutChecked':True}

def update_source(update, before, intent):
    out=Path(update['output']);p=tomllib.loads((out/'project.toml').read_text());old=tomllib.loads((Path(before['project'])/'project.toml').read_text())
    for s in p['sounds']:
        if s['id']==intent['target']:
            previous=next(x for x in old['sounds'] if x['id']==s['id'])
            q=dict(s);q['source_import']=previous['source_import'];assert q==previous
            s['source_import']=previous['source_import']
    p['generation']=old['generation'];assert p==old,'Update changed unrelated native source semantics'
    before_root=Path(before['project']);before_files={x.relative_to(before_root).as_posix() for x in before_root.rglob('*') if x.is_file()};after_files={x.relative_to(out).as_posix() for x in out.rglob('*') if x.is_file()};assert after_files==before_files|{'media-source-ledger.json'}
    changed_files={'project.toml','source-provenance-v3.json','.sme-v3-history/origin.toml','.sme-v3-history/journal.json','media-source-ledger.json',next(x['source'] for x in old['sounds'] if x['id']==intent['target'])}
    for name in before_files-changed_files: assert (before_root/name).read_bytes()==(out/name).read_bytes(),name
    journal=json.loads((out/'.sme-v3-history/journal.json').read_text());assert journal['generations']==[]
    assert (out/'.sme-v3-history/origin.toml').read_bytes()==(out/'project.toml').read_bytes()
    ledger=json.loads((out/'media-source-ledger.json').read_text());assert len(ledger['sources'])==16
    source=tomllib.loads((out/'project.toml').read_text())
    for row in ledger['sources']:
        sound=next(x for x in source['sounds'] if x['id']==row['sound']);assert row['path']==sound['source'];assert row['sha256']==sha(out/row['path'])==sound['source_import']['source_hash'];assert row['bytes']==(out/row['path']).stat().st_size
        if row['sound']==intent['target']:
            assert row['license']==update['manifest']['license'];assert row['original_filename']==update['manifest']['filename'];assert row['declaration']=='user_declared'
        else: assert row['declaration']=='existing_baseline'
    return {'profile':update['profile'],'exactUnrelatedTomlEquality':True,'historyEmpty':True,'ledgerAll16Bound':True}

def pcm(path):
    b=Path(path).read_bytes();assert b[:4]==b'RIFF' and b[8:12]==b'WAVE';offset=12;fmt=None;data=None
    while offset+8<=len(b):
        name=b[offset:offset+4];n=struct.unpack_from('<I',b,offset+4)[0];payload=b[offset+8:offset+8+n]
        if name==b'fmt ':fmt=struct.unpack_from('<HHIIHH',payload)
        if name==b'data':data=payload
        offset+=8+n+(n%2)
    assert fmt and data is not None;tag,channels,rate,_,_,bits=fmt
    assert (tag,bits) in [(1,16),(3,32)],fmt
    values=struct.unpack('<'+('h' if tag==1 else 'f')*(len(data)//(bits//8)),data)
    return fmt,[v/32768 if tag==1 else v for v in values]

def main():
    assert len(sys.argv)==3,__doc__
    report_path,pin_path=map(lambda p:Path(p).resolve(),sys.argv[1:]);report=json.loads(report_path.read_text());pin=json.loads(pin_path.read_text())
    assert report['status']=='passed' and report['allOwnersAndNativeClosedAndAbsent'];assert sha(pin['path'])==pin['sha256'];assert Path(pin['path']).read_bytes()[:4]==b'\x7fELF'
    intent=json.loads((report_path.parent/'test-intentions.json').read_text());fixtures=report['fixtures']
    builds={b['name']:b for b in report['builds']};assert set(builds)=={'ordinary-before','ordinary-after','cue-before','cue-edit-audition','cue-saved-build'}
    root=report_path.parent/'independent-media-oracles';root.mkdir(mode=0o700);results=[];negatives=[];sources=[];differences=[];updates=[];zips=[]
    try:
        for b in builds.values():
            assert b['intendedStateIds']==intent['route']==json.loads(Path(b['expectedRoute']).read_text());assert b['allExpectedLayers']==intent['layers'];assert b['expectedStateTrackCounts']==intent['counts'];sources.append(source(b,intent,fixtures,report['updates']));assert sha(Path(b['render'])/'output.wav')==b['wavSha256']
            for i,layer in enumerate(b['expectedLayers']):
                name=f"{b['name']}-track-{i}";output=root/(name+'.json');args=arguments(pin['path'],b,layer,b['expectedRoute'],output);persist(root/(name+'-argv.json'),args)
                code=invoke(args,root/(name+'.log'));assert code==0,(name,code);e=json.loads(output.read_text());metrics=verify(e,b)
                results.append({'name':name,'report':str(output),'sha256':sha(output),'metrics':metrics});persist(root/'progress.json',{'results':results,'negatives':negatives,'sources':sources})
        for profile,after in [('ordinary','ordinary-after'),('cue','cue-edit-audition')]:
            before=builds[profile+'-before'];b=builds[after]
            fmt,a=pcm(Path(before['render'])/'output.wav');fmt2,c=pcm(Path(b['render'])/'output.wav');assert fmt==fmt2 and len(a)==len(c)
            delta=[abs(x-y) for x,y in zip(a,c)];changed=sum(d>6e-5 for d in delta);assert changed>0
            differences.append({'profile':profile,'before':before['name'],'after':b['name'],'samples':len(a),'samplesDifferingOverTolerance':changed,'maxAbsoluteDifference':max(delta),'rmsDifference':(sum(d*d for d in delta)/len(delta))**0.5,'threshold':6e-5,'onlyAudioInputChange':'sound-1-bass replacement','cueAfterAlsoHasLayoutOnlyEdit':profile=='cue'})
            updates.append(update_source(next(x for x in report['updates'] if x['profile']==profile),before,intent))
            layer=dict(b['expectedLayers'][0]);layer['sound']='sound-2-motif';name=profile+'-wrong-sound-countermodel';output=root/(name+'.json');args=arguments(pin['path'],b,layer,b['expectedRoute'],output);persist(root/(name+'-argv.json'),args);code=invoke(args,root/(name+'.log'));assert code!=0
            e=json.loads(output.read_text());assert e['result']=='failed' and e['error_name']=='SceneGraphOracleMismatch';negatives.append({'name':name,'exitCode':code,'report':str(output),'scope':'Expected authored layer/sound binding rejection; not claimed to reach PCM comparator'})
        for exported in report['exports']:
            archive=Path(exported['zip']);assert sha(archive)==exported['sha256'];source_root=Path(exported['sourceProject']);checked=0
            with zipfile.ZipFile(archive) as z:
                assert z.testzip() is None;assert all(x.compress_type==zipfile.ZIP_STORED for x in z.infolist());manifest=json.loads(z.read('manifest.json'));names=z.namelist();assert len(names)==len(set(names))
                for e in manifest['inventory']:
                    name=e['path']+('/' if e['kind']=='directory' else '');data=z.read(name);assert len(data)==e['bytes'];assert hashlib.sha256(data).hexdigest()==e['sha256']
                    if name.startswith('project/') and e['kind']!='directory':assert data==(source_root/name.removeprefix('project/')).read_bytes();checked+=1
                    for forbidden in [str(report_path.parent),str(source_root),str(pin['path'])]:assert forbidden.encode() not in data
            zips.append({'zip':str(archive),'allInventoryBytesAndHashesChecked':True,'projectFilesCompared':checked,'privatePathAudit':True,'actualTokenOriginAuditAtCreation':exported['actualSecretsAudited']})
        assert sha(pin['path'])==pin['sha256']
        summary={'status':'passed','positive':results,'negative':negatives,'sources':sources,'updates':updates,'actualPcmChanges':differences,'zipChecks':zips,'oraclePin':pin,'pcmTolerance':6e-5,'allProcessesReaped':True,'bitExactPcmClaim':False,'deviceOrAllBoundaryClaim':False}
        persist(root/'summary.json',summary);persist(report_path.parent/'qualified-report.json',{**report,'independentPcmOracleRun':True,'independentPcmChecks':len(results),'countermodelChecks':len(negatives),'oracleSummary':str(root/'summary.json')});print(json.dumps({'status':'passed','positive':len(results),'negative':len(negatives)}))
    except BaseException as e:
        persist(root/'failure.json',{'error':repr(e),'positive':results,'negative':negatives,'sources':sources,'differences':differences,'updates':updates});raise
if __name__=='__main__':main()
