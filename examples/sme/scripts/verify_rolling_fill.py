#!/usr/bin/env python3
"""Check real rolling-fill bundles; --script checks source only, never runtime.

PCM16 verifies the observed float metrics within quantization error, not the
unretained exact f32 hash. Deterministic Worker cadence is not disk-latency proof.
"""
import argparse
import array
import hashlib
import io
import json
import math
import os
from pathlib import Path
import sys
import tomllib
import wave
import verify_stream as shared

ROOT = Path(__file__).resolve().parent
EXAMPLE = ROOT.parent
MAX_FRAMES = shared.MAX_FRAMES
MAX_OUTPUT = shared.MAX_OUTPUT
MAX_TRACE = shared.MAX_TRACE
MAX_TRACE_LOGICAL = shared.MAX_TRACE_LOGICAL
MAX_TRACE_LINE = shared.MAX_TRACE_LINE
require = shared.require
integer = shared.integer
name_hash = shared.name_hash
decode_trace = shared.decode_trace
check_trace_value = shared.check_trace_value
bundle_directory = shared.bundle_directory
read_regular_at = shared.read_regular_at
MEMORY_SUM_FIELDS = shared.MEMORY_SUM_FIELDS
PHASE_ID = ('context', 'asset_generation', 'transport_epoch', 'plan_id', 'plan_epoch', 'phase_id')
SEGMENTS = tuple(name_hash(s) for s in ('explore-loop', 'rolling-tension-fill', 'rolling-combat-fill', 'dialogue-loop'))


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate JSON field')
        result[key] = value
    return result


def load_json(data):
    def bad_constant(value):
        raise ValueError('nonfinite JSON constant: ' + value)
    return json.loads(data, object_pairs_hook=unique_object, parse_constant=bad_constant)


def validate_schema(value, name):
    shared.check_schema(value, load_json((ROOT / name).read_bytes()), name)


def validate_script(value, project=None):
    validate_schema(value, 'rolling-fill-script-schema-v1.json')
    if project is not None:
        require({s['id'] for s in project['states']} >= {value['start_state'], value['target_state']}, 'authored states')
        require(any(t['from'] == 'explore' and t['to'] == 'dialogue' for t in project['transitions']), 'authored route')
        segments = {s['id']: s for s in project['segments']}
        for label in ('rolling-tension-fill', 'rolling-combat-fill'):
            segment = segments[label]
            require(segment['storage'] == 'streaming' and segment['layers']['count'] == 4 and segment['loop_end'] == value['fill_frames'], 'authored long four-stem fill')
    return value


def check_metrics(samples, metrics, label, silent=False):
    require(len(samples) > 0 and metrics['sample_count'] == len(samples), label + ': PCM sample count')
    peak = max(abs(s) for s in samples) / 32767
    rms = math.sqrt(sum(s * s for s in samples) / len(samples)) / 32767
    require(metrics['finite'] and metrics['clipped_samples'] == 0 and 0 <= metrics['nonzero_samples'] <= len(samples), label + ': PCM finite/counts')
    require(metrics['rms'] <= metrics['peak'] < 1 and metrics['non_silent'] == (metrics['rms'] > .00001), label + ': PCM metric consistency')
    quantization = 1 / 32767 + 1e-12
    require(abs(metrics['peak'] - peak) <= quantization and abs(metrics['rms'] - rms) <= quantization, label + ': float/WAV quantization mismatch')
    nonzero = sum(s != 0 for s in samples)
    # A float can quantize to zero, but a nonzero PCM16 sample cannot arise from
    # an exactly zero float. Exact zero is independently checked for held/tail PCM.
    require(nonzero <= metrics['nonzero_samples'], label + ': PCM nonzero count')
    if silent:
        require(peak == rms == 0 and metrics['peak'] == metrics['rms'] == metrics['nonzero_samples'] == 0 and not metrics['non_silent'], label + ': expected exact silence')
    else:
        require(0 < peak < 1 and rms > .00001 and metrics['non_silent'], label + ': silent/clipped WAV')
    return peak, rms


def check_provider(report, refusal=False):
    require(report['provider_fail_open_call'] is None, 'fault-injected provider cannot verify scenario')
    counts = report['provider_counts']
    require(report['provider_stream_count'] == 16 and 0 < report['provider_retained_bytes'] <= report['host_allocator_reservation_bytes'], 'provider stream/memory evidence')
    require(report['provider_destroyed'] and report['shutdown'] == {'sample_leases': 0, 'live_instances': 0}, 'provider/runtime cleanup')
    require(counts['bind_attempts'] == counts['binds'] == counts['unbind_attempts'] == counts['unbound'], 'provider binding balance')
    require(counts['open_attempts'] == counts['opened'] == counts['close_attempts'] == counts['closed'] and counts['live'] == 0, 'provider source balance')
    if refusal:
        require(counts['binds'] in (0, 1) and counts['opened'] == counts['read_attempts'] == 0, 'refused provider inventory')
    else:
        require(counts['binds'] == 1 and counts['opened'] == 16 and counts['read_attempts'] > 0 and report['worker_pumps'] > 0, 'real provider/Worker evidence')


def check_memory(report, script):
    ledger, observations = report['runtime_memory_after_load'], report['runtime_memory_observations']
    require(ledger is not None and len(observations) >= 3, 'memory observation completeness')
    require(observations[0] == {'render_frame': 0, 'usage': ledger}, 'post-admission memory identity')
    frames = [r['render_frame'] for r in observations]
    expected_frames = [0] + [s['observed_frame'] for s in report['observed_segments']] + [script['total_frames']]
    if report['pause'] is not None:
        expected_frames.append(report['pause']['settled_frame'])
    if report['fault_observed_frame'] is not None:
        expected_frames.append(report['fault_observed_frame'])
    require(frames == sorted(expected_frames), 'memory observation frames')
    totals = []
    for observation in observations:
        usage = observation['usage']
        require(not usage['worker_allocations_unobserved'] and usage['resident_pcm_bytes'] == 0 and usage['stream_service_bytes'] > 0, 'memory ledger admission')
        retained = sum(usage[k] for k in MEMORY_SUM_FIELDS)
        require(retained - usage['stream_native_bytes'] <= report['host_allocator_reservation_bytes'], 'observed Zig memory exceeds arena')
        # Native decoder state is outside the Zig arena but inside Service's
        # independent 192 MiB admission allowance. These are not additive limits.
        require(usage['stream_service_bytes'] + usage['stream_native_bytes'] <= report['limits']['service_admission_bytes'], 'Service/native memory exceeds admission')
        totals.append(retained)
    require(any(r['usage']['stream_native_bytes'] > 0 for r in observations), 'missing observed native Opus memory')
    require(report['runtime_peak_observed_retained_bytes'] == max(totals), 'observed retained memory peak')
    require(report['caller_pcm_capacity_bytes'] == script['total_frames'] * 8, 'caller PCM capacity')
    require(report['caller_pcm_capacity_bytes'] <= report['host_allocator_consumed_at_report_bytes'] <= report['host_allocator_reservation_bytes'], 'host allocation bound')


def phase_key(phase):
    return tuple(phase[k] for k in PHASE_ID)


def check_receipt(report, ticket, submitted, deadline, terminal='executed', failure=None):
    require(ticket is not None and ticket['request_id'] > 0 and ticket['context'] == ticket['bank_context'] and ticket['asset_generation'] > 0, 'request ticket identity')
    rows = [r for r in report['observed_receipts'] if r['ticket'] == ticket]
    accepted = [r for r in rows if r['event'] == 'accepted']
    terminals = [r for r in rows if r['event'] == 'terminal']
    require(len(rows) == 2 and len(accepted) == len(terminals) == 1, 'one accepted and one terminal per ticket')
    a, t = accepted[0], terminals[0]
    require(report['observed_receipts'].index(a) < report['observed_receipts'].index(t), 'terminal precedes accepted receipt')
    require(a['accepted_control_tick'] is not None and a['accepted_render_frame'] is not None, 'accepted receipt missing facts')
    require(submitted <= a['accepted_render_frame'] <= a['collected_render_frame'] <= t['collected_render_frame'] <= deadline, 'receipt frame ordering')
    require(a['terminal'] is a['failure'] is a['phase'] is None and t['accepted_control_tick'] is t['accepted_render_frame'] is None, 'receipt event exclusivity')
    require(t['terminal'] == terminal and t['failure'] == failure, 'request terminal/failure')
    if terminal == 'executed':
        p = t['phase']
        require(p is not None and p['outcome'] == 'executed' and submitted <= p['effective_frame'] <= t['collected_render_frame'], 'executed phase timing')
        require(p['context'] == ticket['context'] and p['asset_generation'] == ticket['asset_generation'], 'request phase identity')
    else:
        require(t['phase'] is None, 'rejected request fabricated phase')
    return t


def healthy_diagnostics(state, *, continuity=False):
    # Streamed pause/resume conservatively marks the public V1 diagnostic and
    # observation flags incomplete because its continuity transfer is not
    # replayable. Keep both actual false flags; this exception is used only by
    # the pause-resume case, whose receipts, cancelled suffix, PCM and trace are
    # independently required below. It does not establish general completeness.
    if continuity:
        complete = (state['diagnostics_complete'] is False
                    and state['observation_complete'] is False
                    and state['stream_fault_count'] == 0
                    and state['stream_fault'] is None
                    and state['trace_inputs_dropped'] == state['trace_schedule_dropped'] == 0
                    and state['trace_counter_exhausted'] is False)
    else:
        # Genuine underrun recovery has its separate existing exception.
        complete = shared.diagnostics_healthy(state) if state['stream_fault_count'] == 0 else (state['stream_fault_count'] == 1 and not state['observation_complete'] and state['trace_inputs_dropped'] == state['trace_schedule_dropped'] == 0 and not state['trace_counter_exhausted'])
    return complete and state['dropped_observations'] == state['stream_fault_details_dropped'] == state['source_switch_count'] == 0 and not state['degraded']


def check_paused_state(state, frame):
    # Public pending includes the preserved fill continuation while paused.
    # It is not evidence that the already executed pause request is unsettled;
    # successful terminal receipts and the final no-pending target remain
    # separate mandatory checks in check_scenario.
    require(state is not None and state['render_frame'] == frame
            and state['state'] == 'paused' and state['pending'] is True
            and healthy_diagnostics(state, continuity=True)
            and state['stream_fault_count'] == 0 and state['stream_fault'] is None,
            'paused public status/retained continuation')


def check_pause_suffix(report, paused_phase):
    """Require both actual old-plan cancellations, not just whichever survived.

    Full retained-trace checks separately bind every phase to its real public
    execution/cancellation row. The authored route has two remaining phases
    after fill1: fill2 (phase2), followed by target entry (phase3).
    """
    original = report['observed_segments'][1]['phase']
    identity = ('context', 'asset_generation', 'transport_epoch', 'plan_id', 'plan_epoch')
    phases = [p for p in report['observed_phases'] if all(p[k] == original[k] for k in identity)]
    require(original['phase_id'] == 1 and [p['phase_id'] for p in phases] == [1, 2, 3]
            and phases[0] == original, 'original transition phase inventory/order')
    require(all(p['outcome'] == 'cancelled'
                and report['pause']['submitted_frame'] <= p['effective_frame'] <= paused_phase['effective_frame']
                for p in phases[1:]), 'actual cancelled transition suffix')
    require(not any(p['outcome'] == 'executed' and p['effective_frame'] > paused_phase['effective_frame']
                    for p in phases), 'stale original transition phase after pause')


def check_segments(report, script, samples):
    segments = report['observed_segments']
    require(2 <= len(segments) <= 8 and segments[0]['segment'] == SEGMENTS[0], 'observed segment sequence')
    phases = report['observed_phases']
    require(len({phase_key(p) for p in phases}) == len(phases), 'duplicate observed phase identity')
    for index, segment in enumerate(segments):
        phase = segment['phase']
        require(phase in phases and phase['outcome'] == 'executed' and segment['effective_frame'] == phase['effective_frame'], 'segment phase identity')
        begin, end = segment['effective_frame'], segment['end_frame']
        require(0 <= begin <= segment['observed_frame'] < end <= script['total_frames'] and segment['observed_frame'] - begin <= 256, 'segment observed/effective bounds')
        require(segment['segment'] in SEGMENTS, 'unexpected observed segment')
        if index:
            require(begin == segments[index-1]['end_frame'] and segment['segment'] != segments[index-1]['segment'], 'segment interval continuity')
        matches = [e for e in report['observed_schedule'] if e['kind'] == 'executed' and e['result'] == 'success' and all(e[k] == phase[k] for k in ('context','asset_generation','transport_epoch','plan_id','phase_id')) and e['executed_frame'] == begin]
        require(matches, 'segment lacks actual executed schedule event')
        check_metrics(samples[begin*2:end*2], segment['metrics'], 'segment ' + str(index))
    case = report['case']
    if case in ('normal', 'slow'):
        require(tuple(s['segment'] for s in segments) == SEGMENTS, 'complete four-segment route')
        require(all(s['end_frame'] - s['effective_frame'] == script['fill_frames'] for s in segments[1:3]), 'actual full fill durations')
    elif case == 'undersupply':
        require(tuple(s['segment'] for s in segments) == SEGMENTS[:2], 'undersupply route must stop in first fill')
    else:
        require(tuple(s['segment'] for s in segments) == SEGMENTS, 'pause/resume four-segment route')
        require(segments[2]['end_frame'] - segments[2]['effective_frame'] == script['fill_frames'], 'second fill full duration')
        require(segments[1]['end_frame'] - segments[1]['effective_frame'] >= script['fill_frames'] + script['pause_frames'], 'paused fill duration')
    return segments


def check_fault_commitment(final, script, source_segment):
    # An underrun cancels the route; it cannot commit any different state or
    # segment. Bind both to the authored start and the actual observed source.
    require(source_segment == SEGMENTS[0] and final['rendering_segment'] == 0
            and final['committed_state'] == name_hash(script['start_state'])
            and final['committed_segment'] == source_segment,
            'fault must preserve original committed state/segment')


def check_scenario(report, script, samples):
    case = report['case']
    require(report['selected_fill_mode'] == 'rolling_high_watermark' and report['scenario_verified'] and report['result'] == ('verified_fault_termination' if case == 'undersupply' else 'verified_healthy'), 'rolling scenario classification')
    require(report['healthy_playback'] == (case != 'undersupply'), 'healthy playback classification')
    require(report['rendered_frames'] == script['total_frames'], 'render frame count')
    require(report['start_ticket'] != report['transition_ticket'], 'distinct request tickets')
    start = check_receipt(report, report['start_ticket'], 0, script['start_deadline_frame'])
    segments = check_segments(report, script, samples)
    require(start['phase'] == segments[0]['phase'], 'start phase segment binding')
    final = report['final_state']
    require(final is not None and final['render_frame'] == script['total_frames'] and healthy_diagnostics(final, continuity=case == 'pause-resume') and not final['pending'], 'final state diagnostics/frame')
    drain = report['final_drain']
    require(drain is not None and not drain['shutting_down'] and not drain['unloading'] and not drain['worker_active'] and drain['pending_plans'] == drain['resident_state_transactions'] == drain['resident_reload_transactions'] == 0 , 'final drain state')
    require(4 <= report['max_prepared_stream_windows'] <= 48, 'prepared source window bound')
    require(0 < report['worker_service_rounds'] <= report['worker_pumps'], 'Worker service counters')
    quanta = script['total_frames'] // 256
    require(report['worker_service_rounds'] + report['worker_skipped_quanta'] == quanta, 'Worker cadence count')
    if case == 'slow':
        require(report['worker_service_rounds'] == quanta // script['slow_worker_interval_quanta'] and report['worker_skipped_quanta'] > 0, 'slow Worker cadence')
    elif case != 'undersupply':
        require(report['worker_service_rounds'] == quanta and report['worker_skipped_quanta'] == 0, 'normal Worker cadence')
    tickets = [report['start_ticket'], report['transition_ticket']]
    tail = report['tail_pcm']
    require(tail is not None and tail['end_frame'] == script['total_frames'], 'terminal tail bounds')
    if case == 'undersupply':
        begin, fault_frame = report['undersupply_begin_frame'], report['fault_observed_frame']
        fault = report['fault_state']
        require(begin is not None and fault_frame is not None and fault is not None, 'undersupply observed fault evidence')
        require(begin == ((segments[1]['effective_frame'] + script['intervention_after_fill_frames'] + 255) // 256) * 256 and begin > segments[1]['effective_frame'] + report['limits']['ring_frames'], 'undersupply begins after real rolling playback')
        require(begin < fault_frame <= begin + script['fault_deadline_frames'] and fault['render_frame'] == fault_frame, 'actual fault observation deadline')
        require(report['observed_stream_underruns'] == fault['stream_fault_count'] == final['stream_fault_count'] == 1 and healthy_diagnostics(fault), 'exactly one observed underrun')
        details = fault['stream_fault']
        require(details is not None and final['stream_fault'] == details and details['segment'] == SEGMENTS[1] and begin <= details['boundary_frame'] <= fault_frame, 'public stream fault identity/boundary')
        require(details['asset_generation'] == segments[1]['phase']['asset_generation'] and details['group_incarnation'] > 0, 'public stream fault generation')
        require(details['last_sample_frame'] is not None and details['last_sample_frame'] <= details['boundary_frame'], 'fault last sample boundary')
        check_fault_commitment(final, script, segments[0]['segment'])
        check_receipt(report, report['transition_ticket'], script['transition_at_frame'], fault_frame + script['fault_deadline_frames'], terminal='rejected', failure='cancelled')
        require(report['pause'] is None and report['worker_skipped_quanta'] == (fault_frame - begin) // 256 and fault_frame % 256 == begin % 256 == 0, 'undersupply intervention/Worker cadence')
        require(tail['begin_frame'] == script['total_frames'] - 8192 and segments[-1]['end_frame'] == details['boundary_frame'], 'fault tail/segment interval binding')
        require(drain['prepared_stream_windows'] == 0 and drain['last_error'] in ('stream_underrun', 'cancelled'), 'fault windows not retired')
        check_metrics(samples[tail['begin_frame']*2:tail['end_frame']*2], tail['metrics'], 'fault terminal tail', silent=True)
    else:
        require(report['observed_stream_underruns'] == final['stream_fault_count'] == 0 and final['stream_fault'] is None and report['fault_state'] is report['fault_observed_frame'] is report['undersupply_begin_frame'] is None, 'healthy playback fault evidence')
        require(final['state'] == 'playing' and final['committed_state'] == name_hash(script['target_state']) and final['committed_segment'] == final['rendering_segment'] == SEGMENTS[-1], 'actual final target state')
        require(drain['prepared_stream_windows'] == 4, 'final four active stream windows')
        require(tail['begin_frame'] == script['total_frames'] - 8192 and segments[-1]['end_frame'] == script['total_frames'], 'target tail binding')
        check_metrics(samples[tail['begin_frame']*2:tail['end_frame']*2], tail['metrics'], 'target terminal tail')
        if case == 'pause-resume':
            pause = report['pause']
            require(pause is not None and pause['resume_ticket'] is not None, 'pause/resume evidence')
            submitted, settled, end = (pause[k] for k in ('submitted_frame','settled_frame','hold_end_frame'))
            require(submitted == ((segments[1]['effective_frame'] + script['intervention_after_fill_frames'] + 255) // 256) * 256 and submitted <= settled < end and end - settled == script['pause_frames'], 'pause observation/hold frames')
            check_receipt(report, report['transition_ticket'], script['transition_at_frame'], settled, terminal='rejected', failure='cancelled')
            paused = check_receipt(report, pause['pause_ticket'], submitted, settled)
            resumed = check_receipt(report, pause['resume_ticket'], end, script['total_frames'])
            held_duration = resumed['phase']['effective_frame'] - paused['phase']['effective_frame']
            require(held_duration >= script['pause_frames'] and segments[1]['end_frame'] == segments[1]['effective_frame'] + script['fill_frames'] + held_duration, 'exact paused fill duration')
            check_pause_suffix(report, paused['phase'])
            for state, frame in ((pause['paused_state'], settled), (pause['held_state'], end)):
                check_paused_state(state, frame)
            require(pause['paused_state']['transport_epoch'] == pause['held_state']['transport_epoch'] and pause['paused_state']['rendering_segment'] == pause['held_state']['rendering_segment'] == SEGMENTS[1] and final['transport_epoch'] > pause['paused_state']['transport_epoch'], 'held/resumed transport identity')
            require(pause['held_pcm'] is not None, 'held PCM absent')
            check_metrics(samples[settled*2:end*2], pause['held_pcm'], 'paused hold', silent=True)
            tickets += [pause['pause_ticket'], pause['resume_ticket']]
        else:
            require(report['pause'] is None, 'unexpected pause evidence')
            terminal = check_receipt(report, report['transition_ticket'], script['transition_at_frame'], script['total_frames'])
            require(terminal['phase'] == segments[-1]['phase'], 'transition terminal target phase')
    require(len(report['observed_receipts']) == 2 * len(tickets) and len({t['request_id'] for t in tickets}) == len(tickets) and all(r['ticket'] in tickets for r in report['observed_receipts']), 'receipt inventory')


def admit_bundle(root, refusal=False):
    limits = {'input-script.json': 65536, 'report.json': 256*1024, 'trace.jsonl.gz': MAX_TRACE}
    limits['output.wav'] = MAX_FRAMES*4 + 44
    with bundle_directory(root) as directory:
        raw = read_regular_at(directory, 'artifacts.json', 8192)
        manifest = load_json(raw)
        validate_schema(manifest, 'rolling-fill-artifacts-schema-v1.json')
        records = manifest['files']
        require(len(records) == len(limits) and {r['name'] for r in records} == set(limits), 'artifact inventory')
        with os.scandir(directory) as entries:
            names = set()
            for entry in entries:
                names.add(entry.name)
                require(len(names) <= len(limits) + 1, 'unlisted output')
        require(names == set(limits) | {'artifacts.json'}, 'unlisted output')
        total = sum(r['bytes'] for r in records)
        require(total == manifest['listed_bytes'] and total + len(raw) <= MAX_OUTPUT, 'output budget')
        data = {}
        for record in records:
            require(record['bytes'] <= limits[record['name']], 'artifact declared byte limit')
            content = read_regular_at(directory, record['name'], record['bytes'])
            require(len(content) == record['bytes'] and hashlib.sha256(content).hexdigest() == record['sha256'], 'artifact bytes/hash')
            data[record['name']] = content
    return manifest, data, total


def verify_bundle(root, expect_strict_refusal=False):
    manifest, data, total = admit_bundle(root, expect_strict_refusal)
    report = load_json(data['report.json'])
    validate_schema(report, 'rolling-fill-report-schema-v1.json')
    script = validate_script(load_json(data['input-script.json']))
    require(report['expected'] == script and report['script_sha256'] == hashlib.sha256(data['input-script.json']).hexdigest(), 'script identity')
    require(report['artifacts'] == [r for r in manifest['files'] if r['name'] != 'report.json'], 'report artifact inventory')
    require(all(manifest[k] == report[k] for k in ('result','scenario_verified','healthy_playback')), 'manifest classification disagrees')
    require(report['cleanup_error'] is None and report['provider_destroyed'], 'cleanup failed')
    check_provider(report, expect_strict_refusal)
    require(0 < report['bank_bytes'] <= 32*1024*1024 and 0 < report['host_allocator_consumed_at_report_bytes'] <= 256*1024*1024, 'bank/host bounds')
    require(0 < report['cleanup_rendered_frames'] <= 65536, 'bounded cleanup frames')
    logical = decode_trace(data['trace.jsonl.gz'])
    require(report['trace']['compressed_bytes'] == len(data['trace.jsonl.gz']), 'trace compressed byte count')
    trace_counts = check_retained_trace(logical, report, require_long=not expect_strict_refusal)
    check_trace_bindings(logical, report, expect_strict_refusal)
    check_schedule(report)
    if expect_strict_refusal:
        require(report['selected_fill_mode'] == 'full_span' and report['case'] == 'normal' and report['result'] == 'strict_refusal' and not report['scenario_verified'] and not report['healthy_playback'], 'strict-refusal classification')
        require(report['load_failure'] == 'unsupported_capability' and report['error_name'] is not None, 'real strict load refusal required')
        require(report['rendered_frames'] == report['observed_stream_underruns'] == 0 and report['caller_pcm_capacity_bytes'] == script['total_frames'] * 8 and report['start_ticket'] is report['transition_ticket'] is report['final_state'] is report['pause'] is report['fault_state'] is report['tail_pcm'] is None, 'strict refusal contains playback claims')
        require(not report['observed_segments'] and not report['observed_receipts'] and not report['observed_phases'] and not report['runtime_memory_observations'] and report['runtime_memory_after_load'] is None, 'strict refusal fabricated observations')
        with wave.open(io.BytesIO(data['output.wav']), 'rb') as wav:
            require((wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (2, 2, 48000, 0), 'strict empty WAV')
        require(len(data['output.wav']) == 44 and report['metrics'] == {'sample_count':0,'finite':True,'peak':0,'rms':0,'clipped_samples':0,'nonzero_samples':0,'non_silent':False} and report['pcm_float32le_sha256'] == hashlib.sha256(b'').hexdigest(), 'strict empty PCM evidence')
        return {'scope':'strict_full_span_refusal_integrity','result':'expected_refusal_verified','load_failure':report['load_failure'],'listed_bytes':total}
    require(report['error_name'] is report['load_failure'] is None, 'failed runtime report')
    require(report['bank_content_sha256'] is not None and report['pcm_float32le_sha256'] is not None, 'runtime content hashes absent')
    check_memory(report, script)
    with wave.open(io.BytesIO(data['output.wav']), 'rb') as wav:
        require((wav.getnchannels(),wav.getsampwidth(),wav.getframerate(),wav.getnframes(),wav.getcomptype()) == (2,2,48000,script['total_frames'],'NONE'), 'WAV header/frame count')
        samples = array.array('h', wav.readframes(wav.getnframes()))
    require(len(data['output.wav']) == 44 + script['total_frames']*4, 'canonical WAV byte count')
    if sys.byteorder != 'little':
        samples.byteswap()
    peak, rms = check_metrics(samples, report['metrics'], 'whole WAV')
    check_scenario(report, script, samples)
    return {'scope':'rolling_fill_bundle_integrity','case':report['case'],'result':report['result'],'scenario_verified':True,'healthy_playback':report['healthy_playback'],'frames':report['rendered_frames'],'wav_peak':peak,'wav_rms':rms,'schedule_coverage':report['schedule_coverage'],'trace_records':trace_counts,'listed_bytes':total,'full_task020_complete':False,'full_streaming':False,'full_replay':False,'device_verified':False}


def check_schedule(report):
    rows = report["observed_schedule"]
    require(isinstance(rows, list) and len(rows) <= 256, "schedule array/budget")
    identity = ("context", "command_id", "plan_id", "phase_id", "transport_epoch", "asset_generation")
    numeric = identity + ("request_id", "planned_frame", "executed_frame", "observed_render_frame", "effective_frame", "target_segment")
    keys = set(numeric) | {"kind", "result", "reason"}
    for row in rows:
        require(set(row) == keys and row["kind"] in {"planned", "executed", "rejected"}, "schedule event fields")
        require(all(integer(row[k]) and row[k] >= 0 for k in numeric), "schedule numeric fields")
    planned = [r for r in rows if r["kind"] == "planned"]
    executed = [r for r in rows if r["kind"] == "executed"]
    duplicates = 0
    for category in (planned, executed):
        seen = set()
        for event in category:
            key = tuple(event[k] for k in identity)
            duplicates += key in seen
            seen.add(key)
    require(report["schedule_duplicate_identities"] == duplicates, "schedule duplicate summary disagrees")
    require(duplicates == 0, "duplicate schedule identity")
    pairs = mismatches = 0
    for event in executed:
        # Same first-matching-public-identity rule as the Zig exporter. Absence
        # remains absence; an executed row is never invented as a planned event.
        match = next((r for r in planned if all(r[k] == event[k] for k in identity)), None)
        if match is not None:
            pairs += 1
            mismatches += match["planned_frame"] != event["executed_frame"]
    command_mismatches = sum(r["planned_frame"] != r["executed_frame"] for r in executed)
    phase_fields = ("context", "asset_generation", "transport_epoch", "plan_id", "phase_id")
    terminals = [r["phase"] for r in report["observed_receipts"] if r["event"] == "terminal" and r["terminal"] == "executed"]
    executed_coverage = paired_coverage = 0
    for phase in terminals:
        require(phase is not None, "successful terminal lacks phase")
        matches = [r for r in executed if all(r[k] == phase[k] for k in phase_fields) and r["executed_frame"] == phase["effective_frame"] and r["result"] == "success"]
        executed_coverage += bool(matches)
        paired_coverage += bool(matches) and all(any(all(p[k] == e[k] for k in identity) and p["planned_frame"] == phase["effective_frame"] for p in planned) for e in matches)
    complete = bool(terminals) and paired_coverage == len(terminals) and bool(executed) and pairs == len(executed) == len(planned)
    coverage = "paired_events_complete" if complete else "paired_events_incomplete" if planned else "executed_events_only" if executed else "no_events"
    actual = {"successful_terminal_phases": len(terminals), "terminal_phases_with_executed_events": executed_coverage, "terminal_phases_with_paired_events": paired_coverage, "planned_execution_pairs": pairs, "schedule_frame_mismatches": mismatches, "schedule_duplicate_identities": duplicates, "observed_planned_commands": len(planned), "observed_executed_commands": len(executed), "executed_command_frame_mismatches": command_mismatches, "schedule_coverage_complete": complete, "schedule_coverage": coverage}
    require(all(report[k] == v for k, v in actual.items()), "schedule summary disagrees with observed events")
    require(mismatches == command_mismatches == 0, "observed planned/executed frame mismatch")
    require(executed_coverage == len(terminals), "successful terminal lacks executed event")
    return actual


def check_retained_trace(data, report, require_long=True):
    """Validate actual retained order, not reconstruct a ReplayInputV2 run."""
    require(0 < len(data) <= MAX_TRACE_LOGICAL and data.endswith(b"\n"), "trace byte/newline bound")
    lines = data[:-1].split(b"\n")
    require(lines[0] == b'{"schema":"bugu.sme.retained-trace/v1"}', "trace header")
    counts = {"input": 0, "schedule": 0}
    maxima = dict(counts)
    batches = index = 0
    previous_position = None
    events = []
    input_tags = set("request worker device admission budget acoustic lifecycle generation_intent generation_preparation readiness_snapshot acoustic_observation runtime_step".split())
    schedule_tags = set("event transaction planner_candidate voice_budget bus layer_automation resident_fence".split())
    projection = set("context command_id kind request_id plan_id phase_id transport_epoch asset_generation planned_frame executed_frame observed_render_frame effective_frame target_segment result reason".split())

    def uint(value):
        return integer(value) and 0 <= value < 1 << 64

    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "trace duplicate JSON field")
            result[key] = value
        return result

    def read():
        nonlocal index
        index += 1
        require(index < len(lines), "trace truncated batch")
        value = json.loads(lines[index], object_pairs_hook=unique)
        require(isinstance(value, dict), "trace line object")
        return value

    while index + 1 < len(lines):
        batch = read()
        require(set(batch) == {"kind", "input_begin", "input_count", "schedule_begin", "schedule_count"} and batch["kind"] == "batch", "trace batch header required")
        require(all(uint(batch[k]) for k in batch if k != "kind"), "trace batch integers")
        require(batch["input_count"] + batch["schedule_count"] > 0, "trace empty batch")
        batches += 1
        for kind, tags in (("input", input_tags), ("schedule", schedule_tags)):
            size = batch[kind + "_count"]
            require(batch[kind + "_begin"] == counts[kind] and size <= 4096, "trace batch continuity/capacity")
            maxima[kind] = max(maxima[kind], size)
            for _ in range(size):
                row = read()
                require(set(row) == {"kind", "ordinal", "record"} and row["kind"] == kind and uint(row["ordinal"]) and row["ordinal"] == counts[kind], "trace row kind/ordinal continuity")
                counts[kind] += 1
                record = row["record"]
                require(isinstance(record, dict), "trace public record object")
                if kind == "input":
                    require(set(record) == {"position", "payload"}, "trace input public shape")
                    position = record["position"]
                    require(isinstance(position, dict) and set(position) == {"accepted_control_frame", "control_tick", "input_order"} and all(uint(v) for v in position.values()), "trace input position")
                    current = (position["control_tick"], position["input_order"], position["accepted_control_frame"])
                    require(previous_position is None or (current[:2] > previous_position[:2] and current[2] >= previous_position[2]), "trace input canonical order")
                    previous_position = current
                    record = record["payload"]
                require(isinstance(record, dict) and len(record) == 1 and set(record) <= tags, "trace public union tag")
                tag, payload = next(iter(record.items()))
                check_trace_value(record, "InputPayload" if kind == "input" else "ScheduleEntry")
                if kind == "schedule" and tag == "event":
                    if payload["kind"] in {"planned", "executed", "rejected"}:
                        events.append({k: payload[k] for k in projection})
    require(not require_long or (counts["input"] > 4096 and counts["schedule"] > 0), "trace must exceed original retained input capacity")
    facts = report["trace"]
    require(facts["input_records"] == counts["input"] and facts["schedule_records"] == counts["schedule"], "trace actual record counts")
    require(facts["max_input_batch"] == maxima["input"] and facts["max_schedule_batch"] == maxima["schedule"] and facts["drain_calls"] >= batches, "trace measured batch summary")
    require(all(integer(facts[k]) and 1 <= facts[k] <= 512 for k in ("input_record_bytes", "schedule_record_bytes")), "trace public record size")
    require(facts["copy_buffer_bytes"] == 4096 * (facts["input_record_bytes"] + facts["schedule_record_bytes"]) and facts["buffer_capacity_bytes"] == MAX_TRACE, "trace copy/buffer allocation")
    require(integer(facts["compressor_bytes"]) and 0 < facts["compressor_bytes"] <= 1024 * 1024 and facts["compressor_history_bytes"] == 65536 and facts["serialization_scratch_bytes"] == MAX_TRACE_LINE, "trace compressor allocation")
    require(report["host_allocator_consumed_at_report_bytes"] >= report["caller_pcm_capacity_bytes"] + sum(facts[k] for k in ("copy_buffer_bytes", "buffer_capacity_bytes", "compressor_bytes", "compressor_history_bytes", "serialization_scratch_bytes")), "trace host allocation bound")
    require(facts["serialized_bytes"] == len(data), "trace buffer/serialized bytes")
    require(facts["inputs_dropped"] == facts["schedule_dropped"] == 0 and facts["counter_exhausted"] is False, "trace loss/counter exhaustion")
    # Schedule entries are mixed producer observations, not a globally sorted
    # timeline. Exact projected order is bound to the independent report array.
    require(events == report["observed_schedule"], "trace event projection/order differs from report")
    return counts



def check_trace_bindings(logical, report, refusal=False):
    """Tie real ingress and group-start events to reported request/phase facts.

    This does not pretend these diagnostic channels contain lifecycle admission
    or a replay-complete recording; the report owns the load-failure observation.
    """
    requests = []
    events = []
    for line in logical.splitlines()[1:]:
        row = load_json(line)
        if row.get('kind') == 'input' and 'request' in row['record']['payload']:
            requests.append(row['record'])
        if row.get('kind') == 'schedule' and 'event' in row['record']:
            events.append(row['record']['event'])
    if refusal:
        require(not requests and not report['observed_receipts'], 'strict refusal has request trace')
        return
    script = report['expected']
    expected = [(report['start_ticket'], 'set_state', name_hash(script['start_state']), 0, script['request_ids']['start']),
                (report['transition_ticket'], 'set_state', name_hash(script['target_state']), script['transition_at_frame'], script['request_ids']['transition'])]
    if report['case'] == 'pause-resume':
        pause = report['pause']
        require(pause is not None, 'missing pause facts')
        expected += [(pause['pause_ticket'], 'pause', None, pause['submitted_frame'], script['request_ids']['pause']),
                     (pause['resume_ticket'], 'resume', None, pause['hold_end_frame'], script['request_ids']['resume'])]
    require(len(requests) == len(expected), 'trace request inventory')
    for ticket, kind, state, frame, request_id in expected:
        require(ticket is not None and ticket['request_id'] == request_id, 'authored request ID')
        rows = [r for r in requests if r['payload']['request']['request_id'] == request_id]
        require(len(rows) == 1, 'trace request identity')
        row = rows[0]
        request = row['payload']['request']
        require(request['context'] == ticket['context'] and set(request['payload']) == {kind}, 'trace request operation/context')
        if state is not None:
            require(request['payload'][kind]['state'] == state, 'trace requested state')
        accepted = [r for r in report['observed_receipts'] if r['ticket'] == ticket and r['event'] == 'accepted']
        require(len(accepted) == 1 and row['position']['accepted_control_frame'] == accepted[0]['accepted_render_frame'] == frame and row['position']['control_tick'] == accepted[0]['accepted_control_tick'], 'trace/receipt accepted position')
    if report['case'] == 'undersupply':
        fault = report['fault_state']
        require(fault is not None and fault['stream_fault'] is not None, 'missing public fault detail')
        detail = fault['stream_fault']
        require(any(e['kind'] == 'group' and e['reason'] == 'stream_underrun' and e['source_segment'] == detail['segment'] and e['executed_frame'] == detail['boundary_frame'] and e['asset_generation'] == detail['asset_generation'] for e in events), 'fault lacks actual Render group trace')
        require(not any(e['kind'] == 'executed' and e['result'] == 'success' and e['target_segment'] == SEGMENTS[-1] for e in events), 'target executed after stream fault')
    # Phase identity includes plan_epoch, which the compact report projection
    # intentionally omits. Bind to the actual full public trace as well.
    for phase in report['observed_phases']:
        matches = [e for e in events if all(e[k] == phase[k] for k in PHASE_ID)]
        require(matches, 'observed phase missing trace identity')
        if phase['outcome'] == 'cancelled':
            require(any(e['kind'] == 'cancel_effective' and e['result'] == 'cancelled' and e['effective_frame'] == phase['effective_frame'] for e in matches), 'cancelled phase missing actual trace event')
        if phase['outcome'] == 'executed':
            require(any(e['kind'] == 'executed' and e['result'] == 'success' and e['executed_frame'] == phase['effective_frame'] for e in matches), 'executed phase missing actual trace event')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--script', type=Path)
    parser.add_argument('--bundle', type=Path)
    parser.add_argument('--expect-strict-refusal', action='store_true')
    args = parser.parse_args()
    require(bool(args.script) != bool(args.bundle), 'choose exactly one of --script or --bundle')
    require(not args.expect_strict_refusal or args.bundle is not None, 'strict refusal requires a real bundle')
    if args.script:
        project = tomllib.loads((EXAMPLE / 'rolling-fill-v1/project.toml').read_text())
        script = validate_script(load_json(args.script.read_bytes()), project)
        result = {'scope':'source_script_only_no_runtime_execution','frames':script['total_frames'],'four_stem_fill_frames':script['fill_frames']}
    else:
        result = verify_bundle(args.bundle, args.expect_strict_refusal)
    print(json.dumps(result, sort_keys=True))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, wave.Error) as exc:
        print('rolling-fill verification failed: ' + str(exc), file=sys.stderr)
        sys.exit(1)
