#!/usr/bin/env python3
"""Independent bounded callback-PCM model for one ordinary V3 authored edge.
Consumes independently decoded pre-DSP state references, never output.wav or a
production runtime render. Uses exact receipt coordinates, no time/gain fitting.
"""
import argparse, array, hashlib, json, math, struct, sys, wave
from pathlib import Path

TOLERANCE = 0.00006
LOOP = 384000
EXIT = 96000
FADE = 6000

def sha(data): return hashlib.sha256(data).hexdigest()
def require(ok, message):
    if not ok: raise AssertionError(message)
def read_array(data, kind):
    out = array.array(kind); out.frombytes(data)
    if sys.byteorder != 'little': out.byteswap()
    return out

def model(reference_dir, pcm_path, events_path, bank_path, expected_edge=None):
    reference_dir = Path(reference_dir)
    ref_bytes = (reference_dir / 'reference.json').read_bytes()
    ref = json.loads(ref_bytes)
    require(ref['schema'] == 'bugu.sme.independent-scene-pcm/v1', 'reference schema')
    require(ref['sample_rate'] == 48000 and ref['channels_equal'] is True and ref['format'] == 'f64le', 'reference format')
    require(ref['bank_sha256'] == sha(Path(bank_path).read_bytes()), 'bank identity')
    events_bytes = Path(events_path).read_bytes(); events = json.loads(events_bytes)
    def one(kind):
        rows = [e for e in events if e.get('event') == kind]
        require(len(rows) == 1, f'exactly one {kind}'); return rows[0]
    require(not any(e.get('event') == 'error' for e in events), 'native error')
    ready, start, transition, settled, stop, closed = (one(k) for k in ['ready','start','transition','settled','stop','closed'])
    require(ready['profile'] == 'bugu.sme.ordinary-graph-edge-live/v1', 'profile')
    require(ready['sample_rate'] == 48000 and ready['channels'] == 2 and ready['block_frames'] == 256 and ready['format'] == 'f32le', 'callback format')
    require(ready['backend'] == 'null_callback' and ready['initial_only'] is False and ready['selected_edge'] is True, 'real selected-edge callback')
    require(transition['sequence'] == 1 and settled['sequence'] == 1, 'single command')
    require(transition['edge_id'] == settled['edge_id'] == ready['edge_id'], 'edge identity')
    if expected_edge is not None: require(ready['edge_id'] == expected_edge, 'caller expected edge')
    for e in [start, transition, stop]:
        require(e['terminal'] == 'executed' and isinstance(e['frame'], int) and e['frame'] >= 0, 'executed receipt')
    first, onset, end = start['frame'], transition['frame'], stop['frame']
    require(first < onset < end, 'ordered receipt frames')
    require(onset >= first + EXIT and (onset - first - EXIT) % LOOP == 0, 'authored music boundary, no fitted onset')
    require(isinstance(settled['frame'], int) and settled['frame'] >= onset + FADE and settled['frame'] <= end, 'settled observes completed overlap')
    require(closed['cleanup_complete'] is True and closed['worker_joined'] is True and closed['provider_live'] == 0, 'native cleanup')
    sources = {}
    for row in ref['states']:
        require(row['frames'] == LOOP and row['bytes'] == LOOP * 8, 'fixed ordinary loop')
        name = row['file']; require(Path(name).name == name, 'local reference filename')
        raw = (reference_dir / name).read_bytes()
        require(len(raw) == row['bytes'] and sha(raw) == row['sha256'], 'reference identity')
        values = read_array(raw, 'd'); require(all(math.isfinite(x) for x in values), 'finite reference')
        require(row['id'] not in sources, 'unique state identity'); sources[row['id']] = values
    src, dst = sources[ready['source_state_id']], sources[ready['target_state_id']]
    raw = Path(pcm_path).read_bytes(); pcm = read_array(raw, 'f')
    require(len(raw) % 2048 == 0 and 0 < len(raw) <= 48000 * 8 * 122, 'complete bounded callback blocks')
    total = len(pcm) // 2
    require(total >= end + 512, 'complete stop tail')
    require(end - onset - FADE >= 32768, 'target replenishment beyond ring capacity')
    mismatches = 0; max_error = 0.0; worst = None; counts = dict(pre_start=0, source=0, overlap=0, target=0, stop_ramp=0, post_stop=0)
    for frame in range(total):
        if frame < first: expected = 0.; region='pre_start'; tolerance=0.000001
        elif frame >= end + 32: expected=0.; region='post_stop'; tolerance=0.000001
        else:
            amount = 0. if frame < onset else min(1., (frame-onset)/FADE)
            expected = (1-amount) * src[(frame-first)%LOOP] if amount < 1 else 0.
            if amount > 0: expected += amount * dst[(frame-onset)%LOOP]
            if frame >= end: expected *= (end+32-frame)/32; region='stop_ramp'
            elif frame < onset: region='source'
            elif frame < onset+FADE: region='overlap'
            else: region='target'
            tolerance=TOLERANCE
        counts[region]+=1
        for channel in range(2):
            actual=pcm[frame*2+channel]; require(math.isfinite(actual), f'finite PCM at {frame}/{channel}')
            error=abs(actual-expected)
            if error>max_error: max_error=error; worst=dict(frame=frame,channel=channel,region=region,actual=actual,expected=expected)
            if error>tolerance: mismatches+=1
    report=dict(schema='bugu.graph-edge-live-independent-pcm/v1',result='passed' if mismatches==0 else 'failed',bank_sha256=ref['bank_sha256'],reference_sha256=sha(ref_bytes),pcm_sha256=sha(raw),events_sha256=sha(events_bytes),edge_id=ready['edge_id'],source_state_id=ready['source_state_id'],target_state_id=ready['target_state_id'],start_frame=first,onset_frame=onset,settled_observed_frame=settled['frame'],stop_frame=end,total_frames=total,compared_samples=len(pcm),mismatched_samples=mismatches,max_abs_error=max_error,worst=worst,region_frames=counts,pcm_abs_tolerance=TOLERANCE,silence_abs_tolerance=0.000001,all_overlap_frames_compared=counts['overlap']==FADE,alignment_or_gain_fitted=False,offline_output_used=False,scope='independent Opus decode plus authored layer gain/pan reference; exact receipt-coordinate linear crossfade and 32-frame stop; no device audibility or performance qualification')
    require(counts['overlap']==FADE and counts['stop_ramp']==32,'full fade and stop comparison')
    return report

def fixture(root):
    root=Path(root);root.mkdir(mode=0o700)
    scenes=[]; facts=[]
    for i in range(4):
        stems=[]
        for j in range(4):
            k=i*4+j; name=f'stem{j}'; filename=f'scene{i}-{name}.wav';frequency=110+17*k
            with wave.open(str(root/filename),'wb') as out:
                out.setnchannels(1);out.setsampwidth(2);out.setframerate(48000)
                out.writeframes(b''.join(struct.pack('<h',round(900*math.sin(2*math.pi*frequency*n/48000)+250*math.sin(2*math.pi*(frequency*2)*n/48000))) for n in range(LOOP)))
            data=(root/filename).read_bytes();facts.append(dict(file=filename,bytes=len(data),sha256=sha(data),frames=LOOP,fundamental_hz=frequency))
            stems.append(dict(name=name,path=filename,license='Synthetic verification tone generated for Bugu Live qualification; unrestricted test use.'))
        scenes.append(dict(name=f'scene{i}',stems=stems))
    recipe=dict(schema='bugu.sme.scene-recipe/v1',generation=1,project_name='GraphEdgeLiveVerification',timing=dict(sample_rate_hz=48000,channels=1,loop_start=0,loop_end=LOOP,entry_frame=0,exit_frame=EXIT,fade_frames=FADE,render_quantum=256),preview_preset='two-cycles-v1',scenes=scenes)
    (root/'recipe.json').write_text(json.dumps(recipe,indent=2)+'\n')
    (root/'source-identities.json').write_text(json.dumps(dict(generator='verify_graph_edge_live_pcm.py --make-fixture',sources=facts),indent=2)+'\n')

def main():
    p=argparse.ArgumentParser();p.add_argument('--make-fixture');p.add_argument('--reference-dir');p.add_argument('--pcm');p.add_argument('--events');p.add_argument('--bank');p.add_argument('--expected-edge');p.add_argument('--report');args=p.parse_args()
    if args.make_fixture:fixture(args.make_fixture);return
    require(all([args.reference_dir,args.pcm,args.events,args.bank,args.report]),'oracle arguments')
    try:
        result=model(args.reference_dir,args.pcm,args.events,args.bank,args.expected_edge)
    except Exception as error:
        result=dict(schema='bugu.graph-edge-live-independent-pcm/v1',result='failed',error=str(error))
    Path(args.report).write_text(json.dumps(result,indent=2)+'\n');print(json.dumps(result))
    if result['result']!='passed':sys.exit(1)
if __name__=='__main__':main()
