"""Independent scalar PCM and receipt model for authored timing qualification.
No production mixer, compressor, clock, renderer or output alignment is imported.
The wire verifier must bind all inputs and the independent decoded PCM hashes.
"""
import array
import math
import struct
import sys
from authored_timing_reference_v1 import require, stable_id

TOLERANCE=0.00006

def f32(x):return struct.unpack('<f',struct.pack('<f',x))[0]
def wave(data,channels):
    require(len(data)>=44 and data[:4]==b'RIFF' and data[8:16]==b'WAVEfmt ' and data[36:40]==b'data','canonical WAV')
    require(struct.unpack_from('<I',data,4)[0]==len(data)-8 and struct.unpack_from('<I',data,16)[0]==16,'WAV size')
    require(struct.unpack_from('<HHIIHH',data,20)==(1,channels,48000,96000*channels,channels*2,16),'PCM16 format')
    require(struct.unpack_from('<I',data,40)[0]==len(data)-44 and (len(data)-44)%(channels*2)==0,'PCM extent')
    samples=array.array('h');samples.frombytes(data[44:])
    if sys.byteorder!='little':samples.byteswap()
    return samples,len(samples)//channels


def compare(timing, scene, overlay, sidechain, overlay_source, output_bytes, overlay_bytes, references, runtime_config, expected_route, first_prepare):
    """Only receipts are observations; all musical time expectations derive from source."""
    require(runtime_config=={'kind':'offline','quantum_frames':256,'min_plan_lead_frames':64,'late_race_budget_frames':64},'frozen scheduler, not DSP lookahead')
    stages=scene['stages'];requests=scene['requests'];transitions=scene['transitions']
    require(len(stages)==3 and len(requests)==4 and len(transitions)==2,'two actual transitions')
    origin=stages[0]['entry_frame'];require(0<=origin<=16384,'real Start deadline')
    require([q['submitted_frame'] for q in requests[1:]]==[163840,400128,700416],'exact authored submissions; no postponement')
    require(requests[0]['effective_frame']==origin and 0<=requests[0]['submitted_frame']<=origin<=16384,'actual Start anchor')
    owner={k:requests[0][k] for k in ['phase_context','phase_transport_epoch','phase_asset_generation']}
    for request in requests:
        require(request['terminal']=='executed' and request['accepted_count']==1,'real request execution')
        require(all(request[k]==v for k,v in owner.items()),'same owner/epoch/bank')
        require(request['bank_context']==owner['phase_context'] and request['asset_generation']==owner['phase_asset_generation'],'accepted identity')
    require(all(overlay[k]==v for k,v in owner.items()),'overlay same phase owner')
    require(overlay['requested_frame']==overlay['submitted_frame']==overlay['accepted_frame']==65536,'exact trigger submission')
    require(overlay_source['sync']=='next_beat' and overlay_source['frames']==48000,'frozen source overlay, length not beat duration')
    overlay_pcm,overlay_frames=wave(overlay_bytes,1);require(overlay_frames==48000,'complete resident WAV')
    # This is a captured policy minimum before strictNext, never inferred from onset.
    require(type(first_prepare) is dict and type(first_prepare['minimum_frame']) is int,'actual first prepare required')
    require(first_prepare['position']=={'accepted_control_frame':overlay['accepted_frame'],'control_tick':overlay['accepted_control_tick'],'input_order':overlay['accepted_input_order']},'actual accepted position binding')
    require(first_prepare['minimum_frame']>=overlay['accepted_frame'],'minimum follows acceptance')
    onset,onset_tick=timing.strict_next(max(overlay['accepted_frame']+1,first_prepare['minimum_frame']),origin)
    terminal=onset+overlay_frames
    require(onset_tick==2880 and onset==origin+72000,'source-derived beat selection')
    require(overlay['effective_frame']==onset and overlay['boundary_frame']==terminal and overlay['last_sample_frame']==terminal-1,'actual overlay endpoints')
    require(overlay['terminal_reason']=='natural' and overlay['preparation_failure'] is None and overlay['acknowledged'] is True,'natural lifetime')
    require(terminal<=overlay['drained_observed_frame']<requests[1]['submitted_frame'],'physical drain before state request')
    # Acknowledgement timestamp must be supplied by the lifecycle witness separately;
    # acknowledged=true alone is never evidence that it preceded state request.
    source=timing.source
    state_to_segment={row['id']:None for row in source['states']}
    selectors={row['id']:row for row in source['selectors']}
    for row in source['states']:
        selector=selectors[row['selector']];candidate=source['candidates'][selector['candidates']['first']]
        state_to_segment[row['id']]=candidate['segment']
    source_states={stable_id(name):segment for name,segment in state_to_segment.items()}
    require(len(expected_route)==3 and expected_route[0]==source['initial_state']==expected_route[2] and expected_route[1]!=expected_route[0], 'explicit independent A B A route')
    require([stage['state_id'] for stage in stages]==[stable_id(name) for name in expected_route], 'exact caller-authored route, not any non-A state')
    for index,stage in enumerate(stages):
        require(stage['state_id'] in source_states and stage['entry_frame']==requests[index]['effective_frame'] and stage['track_count']==4,'stage owner and input')
        require(stage['segment_id']==stable_id(source_states[stage['state_id']]),'authored segment identity')
    for index,transition in enumerate(transitions):
        old=stages[index];new=stages[index+1]
        cues=[q for q in timing.cues if q['segment']==source_states[old['state_id']] and q['kind']=='exit'];require(len(cues)==1,'one explicit exit')
        expected_onset=old['entry_frame']+cues[0]['frame']
        source_edges=[edge for edge in source['transitions'] if edge['from']==expected_route[index] and edge['to']==expected_route[index+1]]
        require(len(source_edges)==1, 'unique authored route edge')
        edge=source_edges[0]
        require(transition['edge_id']==stable_id(edge['id']) and transition['from_state']==old['state_id'] and transition['to_state']==new['state_id'], 'exact authored edge identity')
        require(transition['source_segment']==old['segment_id'] and transition['target_segment']==new['segment_id'], 'exact route segment binding')
        require(edge['source_exit']==cues[0]['name'] and edge['fade_ticks']==240 and edge['overlap_frames']==6000, 'source exit cue and fixture fade')
        target_entries=[q for q in timing.cues if q['segment']==source_states[new['state_id']] and q['kind']=='entry']
        require(len(target_entries)==1 and edge['target_entry']==target_entries[0]['name'] and target_entries[0]['tick']==0, 'exact target entry cue')
        request=requests[index+1]
        require(transition['request_id']==request['request_id'] and transition['onset_frame']==request['effective_frame']==new['entry_frame']==expected_onset,'independent subquantum authored cue')
        require(transition['overlap_frames']==6000 and transition['settled_frame']==request['settled_frame']>=expected_onset+6000,'full fade settled')
        require(transition['settled_frame']<requests[index+2]['submitted_frame'],'settled before next request')
    audio,frames=wave(output_bytes,2);require(frames==scene['rendered_frames'],'observed audio extent')
    require(requests[-1]['submitted_frame']<=requests[-1]['effective_frame']<frames,'Stop actually executed')
    require(frames-stages[-1]['entry_frame']<timing.loop_frames,'final render bound before first source seam, not merely Stop time')
    require(all(len(pcm)==timing.loop_frames for pcm in references.values()),'source-length decode')
    covered=bytearray(frames);gain=10**(sidechain['music_gain_db']/20);center=f32(math.sqrt(.5))
    metrics={'compared_samples':0,'mismatched_samples':0,'max_abs_error':0.0,'compared_overlay_frames':0,'compared_fade_frames':0,'compressed_frames':0,'max_reduction_db':0.0}
    def sample(frame,music):
        require(0<=frame<frames and covered[frame]==0,'coverage disjoint');covered[frame]=1
        active=onset<=frame<terminal;addition=f32(overlay_pcm[frame-onset]/32768*center) if active else 0.0
        reduction=min(12,max(0,(20*math.log10(abs(addition))+18)*.75)) if sidechain['sidechain_enabled'] and addition else 0.0
        metrics['compressed_frames']+=reduction>0;metrics['max_reduction_db']=max(metrics['max_reduction_db'],reduction);metrics['compared_overlay_frames']+=active
        mixed=music*gain*10**(-reduction/20)+addition;expected=int(max(-1,min(1,mixed))*32767)/32767
        for ch in range(2):
            error=abs(expected-audio[frame*2+ch]/32767);metrics['compared_samples']+=1;metrics['max_abs_error']=max(metrics['max_abs_error'],error);metrics['mismatched_samples']+=error>TOLERANCE
    for index,stage in enumerate(stages):
        first=stage['entry_frame']+(1024 if index==0 else 6000);last=stages[index+1]['entry_frame'] if index<2 else requests[-1]['submitted_frame']
        require(stage['compare_start_frame']==first and stage['compare_end_frame']==last and first<=last,'declared stable comparison window')
        pcm=references[stage['state_id']]
        for frame in range(first,last):sample(frame,pcm[frame-stage['entry_frame']])
    for index,t in enumerate(transitions):
        old=stages[index];new=stages[index+1];outgoing=1.0;incoming=0.0;step=f32(1/6000)
        for i in range(6000):
            frame=t['onset_frame']+i
            sample(frame,references[old['state_id']][frame-old['entry_frame']]*outgoing+references[new['state_id']][i]*incoming)
            metrics['compared_fade_frames']+=1;outgoing=f32(outgoing-step);incoming=f32(incoming+step)
    require(metrics['compared_overlay_frames']==48000 and metrics['compared_fade_frames']==12000,'full overlay and both fades')
    require(onset>0 and terminal<frames and all(covered[onset-1:terminal+1]),'all overlay samples and exactly one neighboring frame per side')
    boundary=origin+timing.frame(timing.regions[0]['end_tick'])
    require(onset<boundary<terminal and all(covered[boundary-1:boundary+2]),'audible overlay crosses actual tempo boundary')
    checked=[]
    for index,stage in enumerate(stages):
        end=stages[index+1]['entry_frame'] if index<2 else requests[-1]['submitted_frame']
        for region in timing.regions[:-1]:
            frame=stage['entry_frame']+timing.frame(region['end_tick'])
            if frame+1<end:
                require(all(covered[frame-1:frame+2]),'no region-boundary exclusion');checked.append(frame)
    require(frames-sum(covered)==stages[0]['compare_start_frame']+frames-requests[-1]['submitted_frame'],'only startup and stop exclusions')
    require(metrics['mismatched_samples']==0 and metrics['compared_samples']>0,'PCM mismatch')
    if sidechain['sidechain_enabled']:require(metrics['compressed_frames']>0,'must exercise real signal compression')
    else:require(metrics['compressed_frames']==0,'bypass reference')
    return {'metrics':metrics,'proof':{'tolerance':TOLERANCE,'startup_excluded':[0,stages[0]['compare_start_frame']],'stop_excluded':[requests[-1]['submitted_frame'],frames],'overlay_onset':onset,'overlay_terminal':terminal,'overlay_region_boundary':boundary,'overlay_before_boundary_frames':boundary-onset,'overlay_after_boundary_frames':terminal-boundary,'scene_region_boundaries_compared':checked,'all_fades_frames':12000,'final_render_frame':frames,'last_source_elapsed_bound':frames-stages[-1]['entry_frame'],'loop_frames':timing.loop_frames,'no_time_stretch':True,'no_waveform_fitting':True,'overlay_fade_intersection_required':False}}
