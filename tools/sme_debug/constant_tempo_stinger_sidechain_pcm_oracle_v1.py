#!/usr/bin/env python3
"""Independent scalar constant-tempo Stinger + fixed-sidechain PCM qualification.

Inputs are original project/package bytes, real runtime observations and the
separate oracle's pre-DSP decode. No production compressor or mixer is imported.
Startup/stop envelopes are reported as exclusions; every fade and overlay frame
must be covered. A successful lifecycle receipt alone is never PCM proof.
"""
import argparse
import array
import hashlib
import json
import math
import pathlib
import re
import struct
import sys

TOLERANCE = 0.00006
DESCRIPTOR = 'bugu.fixed-sidechain-dsp/v1;rate=48000;buses=Music,Stinger,Master;channels=2;edges=Music>Master:1,Stinger>Master:1;detector=Stinger.post_bus.peak;peak=1;rms=1;threshold=-18;ratio=4;knee=0;attack=0;hold=0;release=0;lookahead=0;makeup=0;signal_cap=12;automation_cap=0;combined_cap=12;meter=4800;peak_weights=L1_R1_max_not_sum;mono_to_stereo=L0.70710678_R0.70710678;music_gain=authored_integer_db;sidechain_enabled=authored_bool;final_mixer_clip=minus1_plus1'
DSP_HASH = hashlib.sha256(DESCRIPTOR.encode()).hexdigest()
OUTER = {'envelope.json','project.toml','sidechain.json','overlay.json','overlay.wav'}
INNER = {'bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'}
RENDER = {'output.wav','report.json','script.json','scene-policy.json','preview-provenance.json','bundle-manifest.json','artifacts.json'} | OUTER

def require(condition, message):
    if not condition:
        raise ValueError(message)

def digest(data):
    return hashlib.sha256(data).hexdigest()

def strict_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate JSON field: ' + key)
        result[key] = value
    return result

def json_bytes(data):
    return json.loads(data, object_pairs_hook=strict_object, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))

def fields(value, names):
    require(type(value) is dict and set(value) == set(names), 'unexpected object fields')
    return value

def read(root, name, limit=16*1024*1024):
    parts = pathlib.PurePosixPath(name)
    require(not parts.is_absolute() and '..' not in parts.parts, 'unsafe relative path')
    candidate = root
    for part in parts.parts:
        candidate = candidate / part
        require(not candidate.is_symlink(), 'symlink input')
    require(candidate.is_file() and candidate.stat().st_size <= limit, 'input is not a bounded regular file')
    return candidate.read_bytes()

def sha(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{64}',value), 'invalid SHA256')
    return value

def identity(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{16}',value) and int(value,16)>0, 'invalid exact identity')
    return value

def number(value):
    require(type(value) is int and 0 <= value <= 2**53-1, 'invalid bounded integer')
    return value

def f32(value):
    return struct.unpack('<f',struct.pack('<f',value))[0]

def wave(data, channels):
    require(len(data)>=44 and data[:4]==b'RIFF' and data[8:16]==b'WAVEfmt ' and data[36:40]==b'data', 'unsupported canonical WAV')
    require(struct.unpack_from('<I',data,4)[0]==len(data)-8 and struct.unpack_from('<I',data,16)[0]==16, 'WAV byte count')
    require(struct.unpack_from('<HHIIHH',data,20)==(1,channels,48000,48000*channels*2,channels*2,16), 'WAV format')
    require(struct.unpack_from('<I',data,40)[0]==len(data)-44 and (len(data)-44)%(channels*2)==0, 'WAV data count')
    samples=array.array('h');samples.frombytes(data[44:])
    if sys.byteorder!='little':samples.byteswap()
    return samples,len(samples)//channels

def metadata(source, wanted):
    found=[]
    for block in re.split(r'(?m)^\s*\[\[\s*author_metadata\s*\]\]\s*$',source.decode('utf8'))[1:]:
        block=re.split(r'(?m)^\s*\[',block,maxsplit=1)[0]
        values={}
        for line in block.splitlines():
            match=re.match(r'^\s*(id|optional|value)\s*=\s*(.*?)\s*$',line)
            if match:
                require(match[1] not in values,'duplicate author metadata field')
                raw=match[2]
                values[match[1]]=raw[1:-1] if raw.startswith("'") and raw.endswith("'") else (json_bytes(raw) if raw!='true' else True)
        if values.get('id')==wanted:
            require(values.get('optional') is True and type(values.get('value')) is str,'invalid author metadata')
            found.append(values['value'].encode())
    require(len(found)==1,'missing or repeated source declaration: '+wanted)
    return found[0]

def qualify(args, result):
    bundle=pathlib.Path(args.bundle).resolve();project=pathlib.Path(args.project).resolve();render=pathlib.Path(args.render).resolve();reference=pathlib.Path(args.reference).resolve()
    require(set(p.name for p in bundle.iterdir())==OUTER|{'scene'},'outer inventory')
    require(set(p.name for p in (bundle/'scene').iterdir())==INNER,'scene inventory')
    require(set(p.name for p in render.iterdir())==RENDER,'render inventory')
    envelope_bytes=read(bundle,'envelope.json');envelope=json_bytes(envelope_bytes)
    fields(envelope,['schema','profile','dsp_contract_version','dsp_contract_sha256','project','sidechain','overlay','audio','scene_manifest','bpm','trigger_at_frame','max_real_voices','max_groups','max_stingers'])
    require(envelope['schema']=='bugu.sme.scene-constant-tempo-stinger-sidechain-bundle/v1' and envelope['profile']=='offline_constant_tempo_v3_resident_stinger_sidechain_v1','composition profile')
    bpm=args.expected_bpm;bar={128:90000,150:76800}[bpm];loop=bar*4
    require(envelope['bpm']==bpm,'explicit expected BPM')
    require(envelope['dsp_contract_version']==1 and sha(envelope['dsp_contract_sha256'])==DSP_HASH,'independent fixed DSP contract')
    require((envelope['max_real_voices'],envelope['max_groups'],envelope['max_stingers'])==(9,3,1),'composition resource contract')
    payloads={}
    for key,name in [('project','project.toml'),('sidechain','sidechain.json'),('overlay','overlay.json'),('audio','overlay.wav'),('scene_manifest','scene/manifest.json')]:
        p=fields(envelope[key],['file','bytes','sha256']);data=read(bundle,name)
        require(p['file']==name and number(p['bytes'])==len(data) and sha(p['sha256'])==digest(data),'outer payload binding: '+name)
        payloads[key]=data
    require(read(project,'project.toml')==payloads['project'],'original project binding')
    require(metadata(payloads['project'],'bugu.fixed-sidechain.v1')==payloads['sidechain'] and metadata(payloads['project'],'bugu.stinger-overlay.v1')==payloads['overlay'],'exact source definitions')
    config=fields(json_bytes(payloads['sidechain']),['schema','profile','music_gain_db','sidechain_enabled'])
    require(config['schema']=='bugu.sme.fixed-sidechain-author/v1' and config['profile']=='v3_stinger_fixed_bus_sidechain_v1','source sidechain profile')
    require(type(config['music_gain_db']) is int and -60<=config['music_gain_db']<=0 and type(config['sidechain_enabled']) is bool,'source sidechain controls')
    require(config['music_gain_db']==args.expect_gain_db and config['sidechain_enabled']==(args.expect_enabled=='true'),'authored controls differ from frozen matrix')
    overlay=fields(json_bytes(payloads['overlay']),['schema','stinger_id','source_path','audio_sha256','frames','sync'])
    require(overlay['schema']=='bugu.sme.stinger-overlay-author/v1' and identity(overlay['stinger_id']),'overlay source profile')
    require(read(project,overlay['source_path'])==payloads['audio'] and sha(overlay['audio_sha256'])==digest(payloads['audio']),'retained overlay WAV')
    overlay_pcm,overlay_frames=wave(payloads['audio'],1)
    require(number(overlay['frames'])==overlay_frames and 0<overlay_frames<=48000,'overlay span')
    manifest=json_bytes(payloads['scene_manifest'])
    require(manifest['project_sha256']==digest(payloads['project']) and manifest['profile']=='bounded_directed_constant_tempo_v1','inner original-source binding')
    timing={'schema':'bugu.sme.constant-tempo/v1','bpm':bpm,'sample_rate':48000,'ppq':960,'meter_numerator':4,'meter_denominator':4,'bar_ticks':3840,'loop_ticks':15360,'bar_frames':bar,'loop_frames':loop,'fade_ticks':bpm*2,'fade_frames':6000}
    require(manifest['constant_tempo']==timing,'independently pinned tempo facts')
    for key,name in [('bank','bank.smebank'),('policy','scene-policy.json'),('script','scene-script.json'),('preview_provenance','preview-provenance.json')]:
        p=fields(manifest[key],['file','bytes','sha256']);data=read(bundle/'scene',name)
        require(p['file']==name and p['bytes']==len(data) and p['sha256']==digest(data),'inner payload binding')
    require(len(manifest['sources'])==16,'source inventory')
    for source in manifest['sources']:
        data=read(project,source['path']);require(source['bytes']==len(data) and source['sha256']==digest(data),'original source hash')
    for name in OUTER:require(read(render,name)==read(bundle,name),'rendered outer copy: '+name)
    for target,name in [('script.json','scene-script.json'),('scene-policy.json','scene-policy.json'),('preview-provenance.json','preview-provenance.json'),('bundle-manifest.json','manifest.json')]:require(read(render,target)==read(bundle/'scene',name),'rendered scene copy')
    artifacts=json_bytes(read(render,'artifacts.json'))
    require(artifacts['schema']=='bugu.sme.scene-constant-tempo-stinger-sidechain-artifacts/v1' and artifacts['result']=='passed' and artifacts['self_hash_excluded'] is True and artifacts['output_budget_bytes']==8*1024*1024,'artifact contract')
    require({p['name'] for p in artifacts['files']}==RENDER-{'artifacts.json'} and len(artifacts['files'])==11,'artifact payload inventory')
    total=0
    for item in artifacts['files']:
        data=read(render,item['name']);require(item['bytes']==len(data) and item['sha256']==digest(data),'artifact payload hash');total+=len(data)
    require(artifacts['listed_bytes']==total and total+len(read(render,'artifacts.json'))<=8*1024*1024,'artifact byte bound')
    report=fields(json_bytes(read(render,'report.json')),['schema','profile','bpm','runtime_config','qualification','pcm_qualified','scene','overlay','sidechain'])
    require(report['schema']=='bugu.sme.scene-constant-tempo-stinger-sidechain-report/v1' and report['qualification']=='runtime_execution_only' and report['pcm_qualified'] is False,'runtime qualification scope')
    require(report['profile']=='offline_constant_tempo_v3_resident_stinger_sidechain_v1' and report['bpm']==bpm,'explicit runtime profile')
    runtime_config=fields(report['runtime_config'],['kind','quantum_frames','min_plan_lead_frames','late_race_budget_frames'])
    require(runtime_config['kind']=='offline' and runtime_config['quantum_frames']==256 and runtime_config['min_plan_lead_frames']==64 and runtime_config['late_race_budget_frames']==64,'frozen actual scheduler configuration')
    scene=report['scene'];fact=report['overlay'];sidechain=report['sidechain']
    require(scene['result']=='passed' and scene['error_name'] is None and scene['cleanup_error'] is None,'scene execution')
    require(all(scene[k] is True for k in ['same_bank','same_session','worker_started','worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','sfx_absence_observed','host_completion_observation_complete']),'scene lifecycle')
    require(all(scene[k]==0 for k in ['provider_live','shutdown_sample_leases','shutdown_live_instances','host_completion_dropped']) and scene['provider_opened']==scene['provider_closed']==16,'retained scene resources')
    require(sidechain['definition_sha256']==digest(payloads['sidechain']) and sidechain['dsp_contract_sha256']==DSP_HASH and sidechain['dsp_contract_version']==1 and sidechain['music_gain_db']==config['music_gain_db'] and sidechain['sidechain_enabled']==config['sidechain_enabled'] and sidechain['pcm_qualified'] is False,'sidechain runtime binding')
    installed=sidechain['installed'];retired=sidechain['retired']
    require(installed['installed'] is True and installed['graphs']==installed['routes']==1 and installed['batches']==0 and installed['failure'] is None,'graph installation')
    require(installed['reserved_bytes']>=installed['graph_allocation_bytes']+installed['bus_metadata_bytes']>0,'fixed graph allocation ledger')
    require(retired['installed'] is False and retired['failure'] is None and all(retired[k]==0 for k in ['reserved_bytes','graphs','routes','batches','graph_dsp_charged_bytes','graph_allocation_bytes','bus_metadata_bytes']) and sidechain['pending_plans_at_close']==0 and sidechain['overlay_slot_at_close'] is False,'graph route and slot release')
    require(retired['install_phase']==installed['install_phase'] and installed['install_phase']['outcome']=='executed','install identity retention')
    if retired['retirement_kind']=='scheduled':require(retired['retire_phase']['outcome']=='executed' and retired['retire_phase']['effective_frame']==retired['retirement_frame'],'real retire phase')
    else:require(retired['retirement_kind']=='render_shutdown' and retired['retire_phase'] is None,'honest Render shutdown retirement')
    stages=scene['stages'];transitions=scene['transitions'];requests=scene['requests']
    require(installed['install_phase']['effective_frame']<stages[0]['entry_frame'] and requests[-1]['submitted_frame']<=retired['retirement_frame']<=scene['rendered_frames'],'graph lifecycle frame ordering')
    for key,source_key in [('phase_context','bank_context'),('phase_transport_epoch','phase_transport_epoch'),('phase_asset_generation','phase_asset_generation')]:require(identity(installed['install_phase'][key])==identity(requests[0][source_key]),'graph phase ownership')
    owner={k:identity(installed['install_phase'][k]) for k in ['phase_context','phase_transport_epoch','phase_asset_generation']}
    for request in requests:
        require(request['terminal']=='executed' and request['accepted_count']==1,'real accepted/executed request')
        require(all(identity(request[k])==v for k,v in owner.items()),'all request phase ownership')
        require(identity(request['bank_context'])==owner['phase_context'] and identity(request['asset_generation'])==owner['phase_asset_generation'],'request bank owner')
    require(all(identity(fact[k])==v for k,v in owner.items()),'audible overlay phase ownership')
    require(identity(fact['transport_epoch'])==owner['phase_transport_epoch'] and identity(fact['asset_generation'])==owner['phase_asset_generation'],'overlay accepted owner')
    for transition,request in zip(transitions,requests[1:-1]):
        require(transition['request_id']==request['request_id'] and transition['onset_frame']==request['effective_frame'] and transition['settled_frame']==request['settled_frame'],'transition actual request/phase binding')
    if retired['retire_phase'] is not None:
        require(all(identity(retired['retire_phase'][k])==v for k,v in owner.items()),'retire phase same owner')
    expected_route=json_bytes(pathlib.Path(args.expected_route).read_bytes())
    references=json_bytes(read(reference,'reference.json'))
    require(references['schema']=='bugu.sme.independent-constant-tempo-scene-pcm/v1' and references['bank_sha256']==digest(read(bundle/'scene','bank.smebank')) and references['sample_rate']==48000 and references['channels_equal'] is True and references['format']=='f64le' and references['quality_reports_verified']==32,'independent decoder binding and quality records')
    require(references['constant_tempo']==timing and scene['constant_tempo']==timing,'reference/runtime tempo binding')
    states={};ids={}
    for state in references['states']:
        data=read(reference,state['file']);require(state['bytes']==len(data)==state['frames']*8 and state['sha256']==digest(data),'independent PCM reference hash')
        pcm=array.array('d');pcm.frombytes(data)
        if sys.byteorder!='little':pcm.byteswap()
        require(len(pcm)==loop and all(math.isfinite(v) for v in pcm),'independent reference extent')
        states[state['id']]=pcm;ids[state['id']]=state['name']
    require([ids[s['state_id']] for s in stages]==expected_route and len(stages)==len(transitions)+1 and len(requests)==len(stages)+1,'explicit authored route')
    require([s['state_id'] for s in stages]==scene['route_state_ids'],'route receipt')
    for stage,request in zip(stages,requests):require(stage['entry_frame']==request['effective_frame'] and stage['track_count']==4,'stage request binding')
    audio_bytes=read(render,'output.wav');audio,frames=wave(audio_bytes,2)
    require(frames==scene['rendered_frames'] and scene['output_sha256']==digest(audio_bytes),'observed PCM identity')
    trigger=number(envelope['trigger_at_frame']);require(trigger>0 and trigger%256==0 and fact['requested_frame']==fact['submitted_frame']==fact['accepted_frame']==trigger,'overlay accepted frame')
    origin=stages[0]['entry_frame'];require(trigger>=origin,'accepted before Start');minimum=trigger+128
    # 128 is the frozen serial scheduler 64 lead + 64 race, NOT DSP lookahead (zero).
    if overlay['sync']=='immediate':onset=minimum
    else:
        require(overlay['sync'] in ['next_beat','next_bar'],'supported sync');period=bar//4 if overlay['sync']=='next_beat' else bar
        onset=origin+((minimum-origin+period-1)//period)*period
    terminal=onset+overlay_frames
    require(fact['effective_frame']==onset and fact['boundary_frame']==terminal and fact['last_sample_frame']==terminal-1 and fact['terminal_reason']=='natural' and fact['preparation_failure'] is None and fact['acknowledged'] is True and terminal<=fact['drained_observed_frame']<=frames,'independently derived complete overlay lifetime')
    require(fact['definition_sha256']==digest(payloads['overlay']) and fact['audio_sha256']==digest(payloads['audio']) and fact['envelope_sha256']==digest(envelope_bytes) and fact['event_id']==overlay['stinger_id'] and fact['sync']==overlay['sync'],'overlay receipt binding')
    gain=10.0**(config['music_gain_db']/20.0);center=f32(math.sqrt(0.5));covered=bytearray(frames)
    metrics={'compared_samples':0,'mismatched_samples':0,'max_abs_error':0.0,'compared_overlay_frames':0,'compared_fade_frames':0,'compressed_frames':0,'max_reduction_db':0.0,'expected_clipped_frames':0}
    def compare(frame,music):
        require(0<=frame<frames and covered[frame]==0,'overlapping or invalid oracle region');covered[frame]=1
        active=onset<=frame<terminal
        addition=f32((overlay_pcm[frame-onset]/32768.0)*center) if active else 0.0
        reduction=0.0
        if config['sidechain_enabled'] and addition:
            reduction=min(12.0,max(0.0,(20.0*math.log10(abs(addition))+18.0)*0.75))
        if active:metrics['compared_overlay_frames']+=1
        if reduction>0:metrics['compressed_frames']+=1
        metrics['max_reduction_db']=max(metrics['max_reduction_db'],reduction)
        mixed=music*gain*10.0**(-reduction/20.0)+addition
        if abs(mixed)>=1:metrics['expected_clipped_frames']+=1
        expected=int(max(-1.0,min(1.0,mixed))*32767.0)/32767.0
        for channel in range(2):
            delta=abs(expected-audio[frame*2+channel]/32767.0)
            metrics['compared_samples']+=1;metrics['max_abs_error']=max(metrics['max_abs_error'],delta)
            if delta>TOLERANCE:metrics['mismatched_samples']+=1
    for index,stage in enumerate(stages):
        start=stage['entry_frame']+(1024 if index==0 else 6000)
        end=stages[index+1]['entry_frame'] if index+1<len(stages) else requests[-1]['submitted_frame']
        require(stage['compare_start_frame']==start and stage['compare_end_frame']==end and start<=end,'stable region boundaries')
        pcm=states[stage['state_id']]
        for frame in range(start,end):compare(frame,pcm[(frame-stage['entry_frame'])%loop])
    step=f32(1.0/6000.0)
    for index,transition in enumerate(transitions):
        previous=stages[index];target=stages[index+1];start=transition['onset_frame']
        require(start==target['entry_frame'] and (start-previous['entry_frame'])%loop==bar and transition['overlap_frames']==6000 and transition['settled_frame']>=start+6000,'independent fixed exit/fade timing')
        outgoing=1.0;incoming=0.0
        a=states[previous['state_id']];b=states[target['state_id']]
        for elapsed in range(6000):
            frame=start+elapsed
            compare(frame,a[(frame-previous['entry_frame'])%loop]*outgoing+b[elapsed]*incoming)
            metrics['compared_fade_frames']+=1
            outgoing=f32(outgoing-step);incoming=f32(incoming+step)
    require(metrics['compared_overlay_frames']==overlay_frames and all(covered[onset-1:terminal+1]),'complete overlay and neighboring samples')
    require(metrics['compared_fade_frames']==6000*len(transitions),'complete fade coverage')
    intersect=sum(1 for t in transitions for f in range(t['onset_frame'],t['onset_frame']+6000) if onset<=f<terminal)
    require(intersect>0,'fixture must actually exercise overlay during a full fade')
    excluded=frames-sum(covered)
    require(excluded==stages[0]['compare_start_frame']+frames-requests[-1]['submitted_frame'],'only declared startup/stop exclusions')
    result.update({'source_hashes_verified':16,'quality_reports_verified':32,'independent_pre_dsp_decoder':True,'production_compressor_imported':False,'waveform_fitting':False,'bpm':bpm,'constant_tempo':timing,'music_gain_db':config['music_gain_db'],'sidechain_enabled':config['sidechain_enabled'],'overlay_onset':onset,'overlay_terminal':terminal,'overlay_frames':overlay_frames,'expected_route':expected_route,'excluded_boundary_frames':excluded,'graph_route_and_slot_released':True,'wav_sha256':digest(audio_bytes),'bank_sha256':references['bank_sha256'],'metrics':metrics})
    result['proof']={'pcm_tolerance':TOLERANCE,'tolerance_frozen_before_execution':True,'quantizer_lsb':1.0/32767.0,'less_than_two_output_lsb':TOLERANCE<2.0/32767.0,'runtime_config':runtime_config,'startup_excluded_range':[0,stages[0]['compare_start_frame']],'stop_excluded_range':[requests[-1]['submitted_frame'],frames],'stable_initial_offset':1024,'fade_frames_required':6000*len(transitions),'fade_frames_compared':metrics['compared_fade_frames'],'overlay_frames_required':overlay_frames,'overlay_frames_compared':metrics['compared_overlay_frames'],'both_overlay_neighbors_covered':bool(covered[onset-1] and covered[terminal]),'overlay_fade_intersection_frames':intersect,'no_waveform_fitting':True,'detector':'actual audible center-pan Stinger stereo max peak; not raw mono','scheduler_margin_is_not_dsp_lookahead':True,'all_request_overlay_and_retire_owner_checks':True,'overlay_neighbor_scope':'exactly one frame immediately before onset and one frame at terminal, both stereo samples'}
    require(metrics['compared_samples']>0 and metrics['mismatched_samples']==0,'independent sidechain PCM mismatch')
    if config['sidechain_enabled']:require(metrics['compressed_frames']>0 and metrics['max_reduction_db']>0,'source did not exercise actual signal compression')

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for flag in ['bundle','project','render','reference','expected-route','report']:parser.add_argument('--'+flag,required=True)
    parser.add_argument('--expected-bpm',type=int,choices=[128,150],required=True)
    parser.add_argument('--expect-gain-db',type=int,required=True)
    parser.add_argument('--expect-enabled',choices=['true','false'],required=True)
    args=parser.parse_args();result={'schema':'bugu.sme.constant-tempo-stinger-sidechain-pcm-oracle/v1','result':'failed','pcm_abs_tolerance':TOLERANCE,'scope':'stable scene regions, all real fades and the complete real overlay plus neighbors; startup/stop envelopes excluded; no realtime or physical-device proof'}
    try:qualify(args,result);result['result']='passed'
    except Exception as error:result['error']=str(error)
    with pathlib.Path(args.report).open('x') as stream:json.dump(result,stream,indent=2);stream.write('\n')
    print(json.dumps(result))
    return 0 if result['result']=='passed' else 1

if __name__=='__main__':raise SystemExit(main())
