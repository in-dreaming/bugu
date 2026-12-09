#!/usr/bin/env python3
"""Pinned independent PCM checks and wrong-valid-route negatives for route audition.
Usage: draft-audition-workflow.oracles.py INTEGRATION_REPORT ORACLE_PIN_JSON
Expected routes come from test intentions saved before HTTP invocation, never
from bundle/runtime claims. No device, all-boundary or lossless Opus claim.
"""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tomllib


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


def authored_source(build, intentions, recipe_file):
    """Independent TOML projection; witness source hash is not semantic authority."""
    root = Path(build['project'])
    p = tomllib.loads((root / 'project.toml').read_text())
    initial = build['name'] == 'ordinary-clean-zero'
    layers = intentions['baseLayers' if initial else 'editedLayers']
    counts = intentions['baseCounts' if initial else 'editedCounts']
    assert p['initial_state'] == 'explore'
    assert [s['id'] for s in p['states']] == intentions['states']
    assert [{k: l[v] for k,v in [('id','id'),('sound','sound'),('gainDb','gain_db'),('segment','segment')]} for l in p['layers']] == layers
    assert [s['layers']['count'] for s in p['segments']] == counts
    expected_edges = [{'id': f'edge-{i}-{s}', 'from': s, 'to': intentions['states'][(i+1)%4]} for i,s in enumerate(intentions['states'])]
    if not initial:
        expected_edges += [{'id':'audition-explore-combat','from':'explore','to':'combat'},
                           {'id':'audition-tension-dialogue','from':'tension','to':'dialogue'}]
    assert [{k:e[k] for k in ['id','from','to']} for e in p['transitions']] == expected_edges
    expected_ticks = intentions['cueTicks'] if build.get('expectedExitTicks') else [3840]*4
    assert [c['tick'] for c in p['cues'] if c['kind']=='exit'] == expected_ticks
    assert len(p['sounds']) == 16 and len({s['id'] for s in p['sounds']}) == 16
    recipe=json.loads(recipe_file.read_text())
    original_stems=[stem for scene in recipe['scenes'] for stem in scene['stems']]
    assert len(original_stems)==16
    for index,(sound,stem) in enumerate(zip(p['sounds'],original_stems)):
        assert sound['id']==f"sound-{index}-{stem['name']}"
        assert sound['source']==f"audio/stem-{index}-{stem['name']}.wav"
        retained=root/sound['source'];original=recipe_file.parent/stem['path']
        assert retained.read_bytes()==original.read_bytes(), (build['name'],sound['id'])
    assert sha(root/'project.toml') == build['sourceSha256']
    manifest = json.loads((Path(build['bundle'])/'manifest.json').read_text())
    # Native oracle independently checks manifest current-source identity again.
    assert manifest['project_sha256']==build['sourceSha256']
    witness = build['sourceWitness']
    assert witness['sourceHash'] == build['sourceSha256']
    if witness['kind']=='test-only-native-save-source-witness':
        for field in ['notProductionSave','notRegistered','generationAndHistoryNotAuditionAuthority']:
            assert witness[field] is True
        assert witness['capturedSourceHash'] != build['sourceSha256']
    return {'sourceSha256':build['sourceSha256'],'allAuthoredLayersChecked':len(layers),
            'trackCounts':counts,'allAuthoredEdgesChecked':len(expected_edges),'exitTicks':expected_ticks,
            'all16RetainedWavsByteEqualOriginalRecipe':True,'witnessGenerationOrHistoryUsedAsAuthority':False}


def main():
    assert len(sys.argv)==3, __doc__
    report_path, pin_path = [Path(p).resolve() for p in sys.argv[1:]]
    report, pin = json.loads(report_path.read_text()), json.loads(pin_path.read_text())
    executable = Path(pin['path']); assert sha(executable)==pin['sha256']
    assert executable.read_bytes()[:4]==b'\x7fELF'
    assert report['status']=='passed' and report['recordedIndependentRouteIntentions'] is True
    assert report['allOwnersAndNativeClosedAndAbsent'] is True
    intentions = json.loads((report_path.parent/'test-intentions.json').read_text())
    recipe_file=Path(json.loads((report_path.parent/'input-identities.json').read_text())['recipeV1'])
    expected = {'ordinary-clean-zero':'zero','ordinary-dirty-default':'ring','ordinary-dirty-custom':'branchA',
                'ordinary-undo-custom':'branchA','ordinary-history-only-zero':'zero','ordinary-saved-build':'branchA',
                'cue-dirty-custom-75025':'branchA','cue-undo-default-75025':'ring','cue-repeated-route-75025':'repeated'}
    assert {b['name'] for b in report['builds']}==set(expected)
    root=report_path.parent/'independent-oracles';root.mkdir(mode=0o700)
    results,negatives,sources,cue_timing=[],[],[],[]
    try:
        for b in report['builds']:
            route=intentions[expected[b['name']]]
            assert b['intendedStateIds']==route and json.loads(Path(b['expectedRoute']).read_text())==route
            assert b['expectedStateTrackCounts']==intentions['baseCounts' if b['name']=='ordinary-clean-zero' else 'editedCounts']
            assert b['allExpectedLayers']==intentions['baseLayers' if b['name']=='ordinary-clean-zero' else 'editedLayers']
            sources.append(dict(name=b['name'],**authored_source(b,intentions,recipe_file)))
            assert sha(Path(b['render'])/'output.wav')==b['wavSha256']
            for index,layer in enumerate(b['expectedLayers']):
                assert layer in b['allExpectedLayers']
                name=f"{b['name']}-track-{index}";output=root/f'{name}.json'
                args=arguments(executable,b,layer,b['expectedRoute'],output);persist(root/f'{name}-command.json',args)
                code=invoke(args,root/f'{name}.log');assert code==0,(name,code)
                e=json.loads(output.read_text());metrics=verify(e,b)
                if b.get('expectedExitTicks'):
                    assert e['actual_exit_frames']==intentions['cueExitFrames']
                    runtime=json.loads((Path(b['render'])/'report.json').read_text())
                    # The pinned runtime contract requires (onset-entry)%384000==exitFrame
                    # (graph_v3.ts validateV3Runtime; native oracle same authored model).
                    # Authored transition remains sample-exact inside the render quantum.
                    # Terminal observation is quantized to the next 256-frame block,
                    # while script stop rounds cumulative exits down to a block.
                    first,second=runtime['stages'][:2]
                    delta=second['entry_frame']-first['entry_frame']
                    assert delta==75025, delta
                    assert second['entry_frame']%256!=0
                    transition=runtime['requests'][1]
                    assert transition['effective_frame']==second['entry_frame']
                    assert transition['terminal_observed_frame']==((second['entry_frame']+255)//256)*256
                    expected_stop=(sum(intentions['cueExitFrames'][intentions['states'].index(s)] for s in route[:-1])//256)*256+51200
                    assert b['expectedStopAtFrame']==expected_stop and runtime['requests'][-1]['submitted_frame']==expected_stop
                    if index==0:cue_timing.append({'name':b['name'],'authoredExitFrame':75025,'observedFirstTransitionDelta':delta,'effectiveFrame':second['entry_frame'],'terminalObservedFrame':transition['terminal_observed_frame'],'stopSubmittedFrame':expected_stop,'quantum':256})
                results.append({'name':name,'report':str(output),'reportSha256':sha(output),'exitCode':code,'pcmAbsTolerance':e['pcm_abs_tolerance'],'metrics':metrics})
                persist(root/'progress.json',{'positive':results,'negative':negatives,'sources':sources})
                print('PASS:',name,flush=True)
            for kind in (['wrong-valid-route'] if b.get('negativeExpectedRoute') else []) + (['wrong-gain'] if b['name'] in ['ordinary-dirty-custom','cue-dirty-custom-75025'] else []):
                layer=dict(b['expectedLayers'][0]);negative_route=b['expectedRoute']
                if kind=='wrong-gain':
                    assert layer['gainDb']==-12;layer['gainDb']=intentions['wrongGainDb'];assert layer['gainDb']==0
                else:
                    negative_route=b['negativeExpectedRoute'];assert json.loads(Path(negative_route).read_text())==intentions['branchB']
                name=b['name']+'-'+kind;output=root/f'{name}.json';args=arguments(executable,b,layer,negative_route,output)
                persist(root/f'{name}-command.json',args);code=invoke(args,root/f'{name}.log');assert code!=0,'Wrong countermodel accepted'
                e=json.loads(output.read_text());assert e['result']=='failed' and e['error_name']=='SceneGraphOracleMismatch',e
                negatives.append({'name':name,'report':str(output),'exitCode':code,'error':e['error_name'],'countermodel':kind})
                persist(root/'progress.json',{'positive':results,'negative':negatives,'sources':sources})
                print('PASS: rejected',name,flush=True)
        assert len(results)==18 and len(negatives)==4 and len(cue_timing)==3
        metrics={'comparedSamples':sum(r['metrics']['compared_samples'] for r in results),
                 'overlapSamplesCompared':sum(r['metrics']['overlap_samples_compared'] for r in results),
                 'stableRegionsCompared':sum(r['metrics']['stable_regions_compared'] for r in results),
                 'mismatchedSamples':sum(r['metrics']['mismatched_samples'] for r in results),
                 'maxAbsError':max(r['metrics']['max_abs_error'] for r in results)}
        unique_results=[r for r in results if r['name'].endswith('-track-0')]
        unique_metrics={'renderCount':len(unique_results),'comparedSamples':sum(r['metrics']['compared_samples'] for r in unique_results),'overlapSamplesCompared':sum(r['metrics']['overlap_samples_compared'] for r in unique_results),'stableRegionsCompared':sum(r['metrics']['stable_regions_compared'] for r in unique_results)}
        summary={'status':'passed','independentPcmChecks':len(results),'negativeChecks':len(negatives),
                 'exactOracleInvocations':len(results)+len(negatives),'oracle':pin,'sources':sources,
                 'results':results,'negatives':negatives,'exactCueTiming':cue_timing,'aggregateMetrics':metrics,'uniqueRenderMetrics':unique_metrics,
                 'countermodelScope':'Wrong authored gain and wrong valid route are rejected by the independent native oracle binding checks; no claim that negative failures reached PCM comparison.',
                 'pcmAbsTolerance':6e-5,'allSteadyAndCrossfadeFramesCompared':True,
                 'startupAndStopEnvelopesExcluded':True,'allBoundaryPcmClaimed':False,
                 'deviceAudioOrListeningClaimed':False,'sourceOriginalPcmLosslessEqualityClaimed':False,
                 'qualityMeasurementsIndependentlyRecomputed':False,'allOracleProcessesClosedAndAbsent':True}
        persist(root/'summary.json',summary)
        persist(report_path.parent/'qualified-report.json',dict(report,independentPcmOracleRun=True,
             independentPcmChecks=len(results),countermodelChecks=len(negatives),independentOracleSummary=str(root/'summary.json'),
             builds=[dict(b,independentPcmOracleRun=True) for b in report['builds']]))
        print(json.dumps({'status':'passed','positive':len(results),'negative':len(negatives),'metrics':metrics}),flush=True)
    except BaseException as error:
        persist(root/'failure.json',{'error':repr(error),'results':results,'negatives':negatives,'sources':sources});raise

if __name__=='__main__':main()
