#!/usr/bin/env python3
"""Independent authored-source timing, actual lifecycle and full scalar PCM oracle.
No production clock/mixer/compressor code. No report values are timing truth.
"""
import argparse,json,pathlib
from authored_scene_evidence_v1 import require,fields,read,sha,digest,identity,number,json_bytes,verify_package,load_reference,DSP_HASH
from authored_timing_reference_v1 import stable_id
from authored_scene_pcm_model_v1 import compare,TOLERANCE


def raw_id(value):
    if type(value) is int:
        require(0<value<2**64,'raw64 identity');return f'{value:016x}'
    return identity(value)


def handle(value):
    fields(value,['index','generation']);require(type(value['index']) is int and value['index']>=0 and type(value['generation']) is int and value['generation']>0,'live handle');return (value['index'],value['generation'])


def verify_witness(package, witness):
    fields(witness,['schema','source_sha256','bank_sha256','timing_sha256','tempo_id','loop_ticks','loop_frames','tick_frames','beats','bars'])
    timing=package['timing'];expected=package['expected']
    require(witness['schema']=='bugu.sme.authored-timing-witness/v1','actual Map witness schema')
    require(witness['source_sha256']==timing.source_sha256 and witness['bank_sha256']==digest(package['payload']['bank']) and witness['timing_sha256']==digest(package['payload']['timing']) and witness['tempo_id']==timing.map_id,'witness identity')
    require(witness['loop_ticks']==timing.loop_tick and witness['loop_frames']==timing.loop_frames,'independent loop facts')
    require(witness['tick_frames']==expected['tick_frames'] and all(type(v) is int for v in witness['tick_frames']),'every actual Map tick compared to source Fraction')
    for key in ['beats','bars']:
        rows=[{**row,'ordinal':i} for i,row in enumerate(expected[key])]
        require(witness[key]==rows,'independently constructed typed '+key+' grid')
    return {'all_ticks_compared':len(expected['tick_frames']),'beats_compared':len(expected['beats']),'bars_compared':len(expected['bars']),'loop_end_is_query_only':True}


def verify_lifecycle(report, timing):
    scene=report['scene'];overlay=report['overlay'];life=fields(report['authored_lifecycle'],['scope','request_tickets','overlay_first_prepare','before_requests','outgoing_retired_observed_frames','outgoing_cursor_upper_bounds','overlay_acknowledged_frame','final_render_frame','final_source_cursor','post_stop_cursor_upper_bound','no_first_loop_seam'])
    require(life['scope']=='actual_control_observations_before_requests_and_conservative_post_stop_bound','observation scope')
    requests=scene['requests'];stages=scene['stages'];transitions=scene['transitions'];before=life['before_requests']
    require(len(before)==4 and before[0] is None and len(stages)==3 and len(transitions)==2,'real pre-request observation inventory')
    owner=requests[0];prior_bank=None;prior_generation=None;groups=set()
    tickets=life['request_tickets'];require(type(tickets) is list and len(tickets)==4,'four actual returned request tickets')
    ticket_bank=None
    for ticket,request in zip(tickets,requests):
        fields(ticket,['context','request_id','bank']);bank=fields(ticket['bank'],['context','handle','asset_generation'])
        require(raw_id(ticket['context'])==raw_id(bank['context'])==request['bank_context']==request['phase_context'],'returned ticket context')
        require(raw_id(ticket['request_id'])==request['request_id'] and raw_id(bank['asset_generation'])==request['asset_generation']==request['phase_asset_generation'],'returned ticket request and bank identity')
        h=handle(bank['handle'])
        if ticket_bank is not None:require(h==ticket_bank,'same actual bank handle for all returned tickets')
        ticket_bank=h
    preparation=fields(life['overlay_first_prepare'],['position','minimum_frame'])
    position=fields(preparation['position'],['accepted_control_frame','control_tick','input_order'])
    require(position=={'accepted_control_frame':overlay['accepted_frame'],'control_tick':overlay['accepted_control_tick'],'input_order':overlay['accepted_input_order']},'first prepare retains actual accepted position, not independent prepare timestamp')
    minimum=number(preparation['minimum_frame']);require(minimum>=number(position['accepted_control_frame']),'actual policy minimum cannot precede acceptance')
    for index,observed in enumerate(before[1:]):
        fields(observed,['context','bank','bank_generation','transport_epoch','group','segment','source_incarnation','frame','cursor','loop_epoch'])
        bank=fields(observed['bank'],['context','handle','asset_generation'])
        require(raw_id(observed['context'])==owner['bank_context']==raw_id(bank['context']),'observer context')
        require(raw_id(observed['transport_epoch'])==owner['phase_transport_epoch'] and raw_id(bank['asset_generation'])==owner['asset_generation'],'observer bank/transport epoch')
        h=handle(bank['handle']);generation=raw_id(observed['bank_generation']);require(h==ticket_bank,'observed bank handle matches actual request tickets')
        if prior_bank is not None:require(h==prior_bank and generation==prior_generation,'same owned bank runtime generation')
        prior_bank=h;prior_generation=generation
        # Ordinary target entry resets its group-local incarnation to 1.
        # It is not a session-global sequence; group+incarnation is identity.
        group=handle(observed['group']);incarnation=raw_id(observed['source_incarnation'])
        require(group not in groups and incarnation=='0000000000000001','distinct ordinary groups, no replacement/fallback source');groups.add(group)
        require(raw_id(observed['segment'])==stages[index]['segment_id'],'observed actual source segment')
        require(observed['loop_epoch']==0 and type(observed['cursor']) is int and 0<=observed['cursor']<timing.loop_frames,'actual source has not looped')
        require(stages[index]['entry_frame']<=number(observed['frame'])<=requests[index+1]['submitted_frame'],'observation render domain')
        require(observed['cursor']==observed['frame']-stages[index]['entry_frame'],'actual paired frame/cursor, no time stretch')
    require(len(life['outgoing_retired_observed_frames'])==len(life['outgoing_cursor_upper_bounds'])==2,'retirement inventory')
    for index,t in enumerate(transitions):
        observed=before[index+1];retired=number(life['outgoing_retired_observed_frames'][index])
        require(retired==t['settled_frame'] and t['onset_frame']+6000<=retired<requests[index+2]['submitted_frame'],'actual outgoing retirement before subsequent command')
        require(t['retired_groups_at_onset']>0 and t['settled_window_count']==4,'actual old group existed and new windows settled')
        bound=observed['cursor']+retired-observed['frame']
        require(life['outgoing_cursor_upper_bounds'][index]==bound<timing.loop_frames,'independent conservative outgoing bound')
    ack=number(life['overlay_acknowledged_frame']);require(overlay['drained_observed_frame']<=ack<requests[1]['submitted_frame'] and overlay['acknowledged'] is True,'actual acknowledge occurred before first state request')
    require(life['final_render_frame']==scene['rendered_frames'] and life['final_source_cursor'] is None,'retired source has no invented final cursor')
    observed=before[3];bound=observed['cursor']+scene['rendered_frames']-observed['frame']
    require(life['post_stop_cursor_upper_bound']==bound<timing.loop_frames and life['no_first_loop_seam'] is True,'observed source plus actual final-render bound before seam')
    return {'actual_source_observations':3,'request_identity_scope':'actual returned ticket context, request ID, bank handle and asset generation; receipt transport epoch','observation_identity_scope':'same bank handle and runtime generation across three actual observations','overlay_first_prepare':preparation,'actual_ack_frame':ack,'outgoing_upper_bounds':life['outgoing_cursor_upper_bounds'],'post_stop_upper_bound':bound,'final_cursor_scope':'source retired; no final cursor asserted','all_sources_no_first_loop_seam':True}


def qualify(args):
    bundle=pathlib.Path(args.bundle).resolve();project=pathlib.Path(args.project).resolve();render=pathlib.Path(args.render).resolve();reference=pathlib.Path(args.reference).resolve()
    package=verify_package(bundle,project);timing=package['timing'];expected_bytes=pathlib.Path(args.expected_timing).read_bytes()
    require(json_bytes(expected_bytes)==package['expected'],'independent source recomputation, not trusting fixture expected file')
    route=json_bytes(pathlib.Path(args.expected_route).read_bytes());require(type(route) is list and len(route)==3,'explicit frozen route')
    states={row['id'] for row in timing.source['states']};require(all(name in states for name in route),'route source states')
    rows=[]
    for i,(operation,at,deadline) in enumerate([('start',0,16384),('state',163840,399872),('state',400128,700160),('stop',700416,708608)]):
        rows.append({'action_id':i+1,'action':operation,'state_id':stable_id(route[i]) if i<3 else None,'at_frame':at,'deadline_frame':deadline})
    require(json_bytes(package['payload']['script'])=={'schema':'bugu.sme.scene-graph-script/v1','actions':rows},'frozen authored script, no delayed commands')
    files={'output.wav','bundle-manifest.json','project.toml','authored-policy.json','timing.json','scene-script.json','source-provenance.json','timing-witness.json','overlay.json','overlay.wav','sidechain.json','report.json','artifacts.json'}
    require(set(p.name for p in render.iterdir())==files,'exact render inventory')
    for key,name in [('project','project.toml'),('policy','authored-policy.json'),('timing','timing.json'),('script','scene-script.json'),('provenance','source-provenance.json'),('overlay','overlay.json'),('audio','overlay.wav'),('sidechain','sidechain.json')]:require(read(render,name)==package['payload'][key],'render copies input: '+name)
    require(read(render,'bundle-manifest.json')==read(bundle,'manifest.json'),'render original manifest')
    artifacts=fields(json_bytes(read(render,'artifacts.json')),['schema','result','files','listed_bytes','output_budget_bytes','self_hash_excluded'])
    require(artifacts['schema']=='bugu.sme.authored-scene-artifacts/v1' and artifacts['result']=='passed' and artifacts['self_hash_excluded'] is True and artifacts['output_budget_bytes']==8*1024*1024,'artifact contract')
    require(len(artifacts['files'])==12 and {f['name'] for f in artifacts['files']}==files-{'artifacts.json'},'artifact inventory')
    total=0
    for f in artifacts['files']:
        fields(f,['name','bytes','sha256']);data=read(render,f['name']);require(f['bytes']==len(data) and f['sha256']==digest(data),'artifact actual bytes');total+=len(data)
    require(total==artifacts['listed_bytes'] and total+len(read(render,'artifacts.json'))<=artifacts['output_budget_bytes'],'artifact bound')
    report=fields(json_bytes(read(render,'report.json')),['schema','profile','source_sha256','timing_sha256','runtime_config','qualification','pcm_qualified','authored_lifecycle','scene','overlay','sidechain'])
    require(report['schema']=='bugu.sme.authored-scene-report/v1' and report['profile']=='bounded_authored_scene_v1' and report['source_sha256']==timing.source_sha256 and report['timing_sha256']==digest(package['payload']['timing']),'actual runtime identity')
    require(report['qualification']=='runtime_execution_only' and report['pcm_qualified'] is False,'no self-certifying PCM claim')
    scene=report['scene'];overlay=report['overlay'];dsp=report['sidechain'];definition=package['sidechain']
    require(scene['result']=='passed' and scene['error_name'] is None and scene['cleanup_error'] is None,'runtime completed')
    require(all(scene[k] is True for k in ['same_bank','same_session','worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','sfx_absence_observed','host_completion_observation_complete']),'actual lifecycle')
    require(all(scene[k]==0 for k in ['provider_live','shutdown_sample_leases','shutdown_live_instances','host_completion_dropped']) and scene['provider_opened']==scene['provider_closed']==16,'resource lifetime')
    require(scene['state_count']==4 and scene['edge_count']==5 and len(scene['route_state_ids'])==3 and len(scene['route_edge_ids'])==2,'four-state bank, only two states exercised')
    require(definition['sidechain_enabled']==(args.expect_enabled=='true') and definition['music_gain_db']==args.expect_gain_db,'frozen pair controls')
    require(dsp['definition_sha256']==digest(package['payload']['sidechain']) and dsp['dsp_contract_version']==1 and dsp['dsp_contract_sha256']==DSP_HASH and dsp['music_gain_db']==definition['music_gain_db'] and dsp['sidechain_enabled']==definition['sidechain_enabled'] and dsp['pcm_qualified'] is False,'fixed DSP binding')
    installed=dsp['installed'];retired=dsp['retired'];require(installed['installed'] is True and installed['graphs']==installed['routes']==1 and installed['batches']==0 and installed['failure'] is None,'real graph installation')
    require(installed['reserved_bytes']>=installed['graph_allocation_bytes']+installed['bus_metadata_bytes']>0,'graph allocation ledger')
    require(retired['installed'] is False and retired['failure'] is None and all(retired[k]==0 for k in ['reserved_bytes','graphs','routes','batches','graph_dsp_charged_bytes','graph_allocation_bytes','bus_metadata_bytes']) and dsp['pending_plans_at_close']==0 and dsp['overlay_slot_at_close'] is False,'actual graph/route/slot retirement')
    require(retired['install_phase']==installed['install_phase'] and installed['install_phase']['outcome']=='executed','install identity')
    require(installed['install_phase']['effective_frame']<scene['stages'][0]['entry_frame'] and scene['requests'][-1]['submitted_frame']<=retired['retirement_frame']<=scene['rendered_frames'],'graph phase chronology')
    owner={k:scene['requests'][0][k] for k in ['phase_context','phase_transport_epoch','phase_asset_generation']}
    require(all(installed['install_phase'][k]==v for k,v in owner.items()),'graph owner')
    if retired['retirement_kind']=='scheduled':
        require(retired['retire_phase']['outcome']=='executed' and retired['retire_phase']['effective_frame']==retired['retirement_frame'] and all(retired['retire_phase'][k]==v for k,v in owner.items()),'real scheduled graph retirement')
    else:require(retired['retirement_kind']=='render_shutdown' and retired['retire_phase'] is None,'honest render shutdown retirement')
    require(overlay['definition_sha256']==digest(package['payload']['overlay']) and overlay['audio_sha256']==digest(package['payload']['audio']) and overlay['envelope_sha256']==digest(read(bundle,'manifest.json')) and overlay['event_id']==package['overlay']['stinger_id'] and overlay['sync']==package['overlay']['sync'],'overlay declaration binding')
    witness=json_bytes(read(render,'timing-witness.json'));clock_proof=verify_witness(package,witness);lifecycle=verify_lifecycle(report,timing)
    decoded=load_reference(reference,package,expected_bytes);wav_bytes=read(render,'output.wav');require(scene['output_sha256']==digest(wav_bytes),'runtime actual audio hash')
    result=compare(timing,scene,overlay,definition,package['overlay'],wav_bytes,package['payload']['audio'],decoded,report['runtime_config'],route,report['authored_lifecycle']['overlay_first_prepare'])
    return {'schema':'bugu.sme.independent-authored-scene-pcm-oracle/v1','result':'passed','wav_sha256':digest(wav_bytes),'bank_sha256':digest(package['payload']['bank']),'timing_source':package['expected'],'metrics':result['metrics'],'proof':result['proof'],'clock_proof':clock_proof,'lifecycle':lifecycle,'bank_states':4,'bank_edges':5,'script_states_exercised':2,'script_transitions':2,'sidechain_enabled':definition['sidechain_enabled'],'source_hashes_verified':16,'quality_records_verified':32}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ['bundle','project','render','reference','expected-timing','expected-route','report']:parser.add_argument('--'+name,required=True)
    parser.add_argument('--expect-enabled',choices=['true','false'],required=True);parser.add_argument('--expect-gain-db',type=int,required=True);args=parser.parse_args()
    try:result=qualify(args)
    except Exception as error:result={'schema':'bugu.sme.independent-authored-scene-pcm-oracle/v1','result':'failed','error':repr(error),'pcm_abs_tolerance':TOLERANCE}
    with pathlib.Path(args.report).open('x') as stream:json.dump(result,stream,indent=2);stream.write('\n')
    print(json.dumps({'result':result['result'],'error':result.get('error'),'metrics':result.get('metrics')}))
    return 0 if result['result']=='passed' else 1

if __name__=='__main__':raise SystemExit(main())
