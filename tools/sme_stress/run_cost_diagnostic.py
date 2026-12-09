#!/usr/bin/env python3
"""One frozen, bounded software diagnostic; never a TASK022 acceptance PASS.

Reuses the existing validated process-custody supervisor. No builds, fetching,
priority/affinity changes, repeat-until-pass, shell interpolation or native audio.
All output is private evidence; this script performs no publication.
"""
from __future__ import annotations
import argparse
import hashlib
import importlib.util
import json
import math
import os
from pathlib import Path
import platform
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import time
from datetime import datetime, timezone

ORDER = (('A', 'B', 'D', 'C'), ('B', 'C', 'A', 'D'),
         ('C', 'D', 'B', 'A'), ('D', 'A', 'C', 'B'))
COUNTS = {'qualification': (128, 4096), 'formal': (1024, 32768)}
CALIBRATION = 8192
CAPS = {'report.json': 256 * 1024, 'internal.bin': 8 * 1024 * 1024,
        'receipts.bin': 4 * 1024 * 1024, 'external.bin': 1024 * 1024}
WIRE_CAPS = {'trace-wire.bin': 8 * 1024 * 1024,
             'allocator-wire.bin': 1024 * 1024, 'diagnostic-wire.json': 256 * 1024}
CONTROLLED_MODE = 'standalone_profiler_cpu_observer_v1'
CPU_CAPACITY = 8 * (CALIBRATION + 2 * COUNTS['qualification'][1])
CONTROLLED_CAPS = {'thread-cpu.bin': CPU_CAPACITY, 'controlled-timing.json': 256 * 1024}
WIRE_TOTAL_CAP = 128 * 1024 * 1024
WIRE_ALLOCATOR_CAP = 512 * 1024 * 1024
SUCCESS_STDOUT = b'cost-probe-v1 ok\n'
CANCEL_REQUESTED = False

def request_cancel(_signum, _frame):
    # Do not raise through an owned child wait. Existing supervision remains
    # responsible for natural exit or its fixed timeout/verified reap.
    global CANCEL_REQUESTED
    CANCEL_REQUESTED = True
HEX = set('0123456789abcdef')


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(chunk)
    return h.hexdigest()


def reject_duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('duplicate JSON key')
        result[key] = value
    return result


def read_json(path, cap):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > cap:
        raise ValueError('invalid bounded JSON file')
    return json.loads(path.read_text('utf-8'), object_pairs_hook=reject_duplicates,
                      parse_constant=lambda _: (_ for _ in ()).throw(ValueError('nonfinite JSON')))


def sha(value):
    return isinstance(value, str) and len(value) == 64 and set(value) <= HEX


def positive_int(value):
    return type(value) is int and value > 0


def git(root, *args):
    result = subprocess.run(['git', *args], cwd=root, capture_output=True,
                            check=True, timeout=15)
    if len(result.stdout) > 65536:
        raise ValueError('oversized source identity output')
    return result.stdout.decode('utf-8').strip()


def check_identity(root, identity, exe, bank, plan):
    if identity.get('schema_version') != 1 or identity.get('optimize') != 'ReleaseSafe':
        raise ValueError('identity must freeze schema1 ReleaseSafe')
    if identity.get('source_commit') != git(root, 'rev-parse', 'HEAD'):
        raise ValueError('source commit changed')
    if identity.get('source_tree') != git(root, 'rev-parse', 'HEAD^{tree}'):
        raise ValueError('source tree changed')
    if git(root, 'status', '--porcelain', '--untracked-files=no'):
        raise ValueError('tracked source is dirty')
    files = {'exe_sha256': exe, 'bank_sha256': bank, 'plan_sha256': plan,
             'probe_sha256': root / 'tools/sme_stress/cost_probe.zig',
             'runner_sha256': root / 'tools/sme_stress/run_cost_diagnostic.py',
             'supervisor_sha256': root / 'tools/sme/validate.py'}
    for key, path in files.items():
        if not sha(identity.get(key)) or path.is_symlink() or not path.is_file():
            raise ValueError('missing frozen identity input: ' + key)
        if digest(path) != identity[key]:
            raise ValueError('frozen input changed: ' + key)
    if not identity.get('target') or not identity.get('target_arch') or not identity.get('module_optimization_profile'):
        raise ValueError('actual target/module profile must be declared')


def output_directory(root, relative):
    path = Path(relative)
    if path.is_absolute() or '..' in path.parts or path.parts[:2] != ('zig-out', 'sme-cost-diagnostic'):
        raise ValueError('output must be new under zig-out/sme-cost-diagnostic')
    current = root
    for component in path.parts:
        current = current / component
        if current.is_symlink():
            raise ValueError('symlink output component')
    if current.exists():
        raise ValueError('output already exists; no overwrite or implicit rerun')
    current.mkdir(parents=True, exist_ok=False)
    return current


def atomic_json(path, value):
    # The parent is a newly created private directory owned by this run.
    pending = path.with_suffix('.pending')
    with pending.open('x', encoding='utf-8') as stream:
        json.dump(value, stream, indent=2, allow_nan=False)
        stream.write('\n')
    os.replace(pending, path)


def quantiles(values):
    if not values or any(type(v) is not int or v <= 0 for v in values):
        raise ValueError('empty/nonpositive clock sample')
    ordered = sorted(values)
    def rank(p):
        return ordered[math.ceil(p * len(ordered)) - 1]
    return {'count': len(values), 'min_ns': ordered[0],
            'median_ns': statistics.median(ordered), 'p99_ns': rank(.99),
            'p999_ns': rank(.999), 'max_ns': ordered[-1]}


def parse_internal(raw, run_id):
    if len(raw) % 32:
        raise ValueError('partial internal record')
    counts, totals, maxima, operations = [0] * 3, [0] * 3, [0] * 3, [0] * 8
    legal = ({0, 1}, {2, 3, 4}, {5, 6, 7})
    for offset in range(0, len(raw), 32):
        actual_id, sequence, nanos, scope, operation, stage, reserved, frames = struct.unpack_from('<QQQBBBBI', raw, offset)
        if actual_id != run_id or scope >= 3 or operation not in legal[scope] or stage > 3 or reserved != 0 or nanos == 0:
            raise ValueError('internal sample binding/category invalid')
        if sequence != counts[scope] or (scope == 0 and frames == 0) or (scope != 0 and frames != 0):
            raise ValueError('internal sequence/frame mismatch')
        counts[scope] += 1
        totals[scope] += nanos
        if totals[scope] > 2 ** 64 - 1:
            raise ValueError('internal total overflow')
        maxima[scope] = max(maxima[scope], nanos)
        operations[operation] += 1
    return counts, totals, maxima, operations


def validate_diagnostic_wire(directory, report, warmup, count):
    """Reconstruct retained observations; never infer retirement or fresh replay.

    Trace stage/index are drain-time annotations, not payload event timestamps.
    Allocation deltas cover the existing Control/render brackets only.
    """
    sidecar = read_json(directory / 'diagnostic-wire.json', WIRE_CAPS['diagnostic-wire.json'])
    if not isinstance(sidecar, dict):
        raise ValueError('diagnostic sidecar must be a JSON object')
    expected = {'schema_version': 1, 'status': 'complete',
                'trace_capacity_bytes': WIRE_CAPS['trace-wire.bin'],
                'allocation_capacity_bytes': WIRE_CAPS['allocator-wire.bin'],
                'allocation_budget_bytes': WIRE_ALLOCATOR_CAP,
                'allocator_budget_exhausted': False,
                'allocation_records': warmup + count}
    for key, value in expected.items():
        if sidecar.get(key) != value or type(sidecar.get(key)) is not type(value):
            raise ValueError('diagnostic wire binding mismatch: ' + key)
    records = sidecar.get('files')
    if not isinstance(records, list) or len(records) != 2 or any(not isinstance(r, dict) for r in records) or {r.get('path') for r in records} != {'trace-wire.bin', 'allocator-wire.bin'}:
        raise ValueError('diagnostic wire manifest mismatch')
    for record in records:
        path = directory / record['path']
        if type(record.get('bytes')) is not int or record['bytes'] != path.stat().st_size or record.get('sha256') != digest(path):
            raise ValueError('diagnostic wire raw bytes/hash mismatch')
    footprints = report['footprint']
    if (footprints.get('retained_trace_capacity_bytes') != WIRE_CAPS['trace-wire.bin'] or
            footprints.get('allocation_delta_capacity_bytes') != WIRE_CAPS['allocator-wire.bin'] or
            footprints.get('allocation_budget_bytes') != WIRE_ALLOCATOR_CAP or
            type(footprints.get('peak_allocator_bytes')) is not int or
            not 0 < footprints['peak_allocator_bytes'] <= WIRE_ALLOCATOR_CAP):
        raise ValueError('actual requested allocator/retained capacity budget mismatch')
    allocation = report['allocation_measurement']
    if not (allocation['measured_start_live_bytes'] <= allocation['measured_max_live_bytes'] <= footprints['peak_allocator_bytes'] and
            allocation['measured_end_live_bytes'] <= allocation['measured_max_live_bytes']):
        raise ValueError('actual live/peak allocator summaries inconsistent')
    raw = (directory / 'trace-wire.bin').read_bytes()
    offset, record_count = 0, 0
    ordinals = {1: 0, 2: 0}
    reconstructed = hashlib.sha256()
    last_annotation = (-1, -1)
    stage_counts = [0, 0, 0, 0]
    while offset < len(raw):
        if len(raw) - offset < 24:
            raise ValueError('partial trace framing')
        version, kind, stage, iteration, ordinal, size, reserved = struct.unpack_from('<HBBIQII', raw, offset)
        offset += 24
        if version != 1 or kind not in ordinals or stage > 3 or reserved != 0 or not 0 < size <= 512 or offset + size > len(raw):
            raise ValueError('invalid bounded trace record framing')
        if ordinal != ordinals[kind]:
            raise ValueError('trace per-type ordinal missing/duplicate')
        if stage in (0, 3):
            if iteration != 0xffffffff:
                raise ValueError('trace setup/cleanup iteration sentinel')
            annotation = (stage, 0)
        else:
            if iteration >= (warmup if stage == 1 else count):
                raise ValueError('trace workload iteration outside fixed stage')
            annotation = (stage, iteration)
        if annotation < last_annotation:
            raise ValueError('trace drain annotation regressed')
        last_annotation = annotation
        reconstructed.update(b'input' if kind == 1 else b'schedule')
        reconstructed.update(raw[offset:offset + size])
        offset += size
        ordinals[kind] += 1
        record_count += 1
        stage_counts[stage] += 1
    trace = report['trace']
    if (type(sidecar.get('trace_records')) is not int or record_count != sidecar['trace_records'] or
            ordinals[1] != trace['inputs'] or ordinals[2] != trace['schedule'] or
            reconstructed.hexdigest() != trace['sha256'] or sidecar.get('trace_sha256') != trace['sha256']):
        raise ValueError('trace raw completeness or reconstructed digest mismatch')
    raw = (directory / 'allocator-wire.bin').read_bytes()
    if len(raw) != (warmup + count) * 24:
        raise ValueError('allocator exact record count/length mismatch')
    total_control, max_control, nonzero_control, total_render = 0, 0, 0, 0
    for ordinal in range(warmup + count):
        version, stage, reserved, index, control, render = struct.unpack_from('<HBBIQQ', raw, ordinal * 24)
        expected_stage = 1 if ordinal < warmup else 2
        expected_index = ordinal if ordinal < warmup else ordinal - warmup
        if version != 1 or stage != expected_stage or reserved != 0 or index != expected_index or render != 0:
            raise ValueError('allocator stage/index completeness or render allocation violation')
        if stage == 2:
            total_control += control
            max_control = max(max_control, control)
            nonzero_control += int(control != 0)
            total_render += render
            if total_control >= 2 ** 64:
                raise ValueError('allocator raw total overflow')
    expected_allocation = {'control_allocator_calls': total_control,
                           'control_allocator_calls_max': max_control,
                           'control_quanta_with_allocator_calls': nonzero_control,
                           'render_allocator_calls': total_render}
    if any(allocation[k] != value for k, value in expected_allocation.items()):
        raise ValueError('allocator per-quantum raw/summary mismatch')
    return {'sidecar_sha256': digest(directory / 'diagnostic-wire.json'),
            'files': records, 'trace_records': record_count,
            'trace_records_by_drain_stage': stage_counts,
            'reconstructed_trace_sha256': reconstructed.hexdigest(),
            'allocation_records': warmup + count, 'derived_measured_allocation': expected_allocation,
            'trace_annotation': 'drain_stage_and_iteration_not_event_or_retirement_time',
            'retirement_observations': 'not_inferred', 'fresh_replay': 'not_performed',
            'requested_allocator_limit_bytes': WIRE_ALLOCATOR_CAP,
            'native_C_OS_other_allocators_included': False}


def retained_output_bytes(root):
    total = 0
    for path in root.rglob('*'):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError('nonregular retained diagnostic output')
        if path.is_file():
            total += path.stat().st_size
            if total > WIRE_TOTAL_CAP:
                raise ValueError('total retained raw/output budget exceeded')
    return total


def signed_quantiles(values):
    """Integer elapsed differences, including genuine negative values; no clamp."""
    if not values or any(type(value) is not int for value in values):
        raise ValueError('empty/noninteger signed samples')
    ordered = sorted(values)
    return {'count': len(values), 'min_ns': ordered[0],
            'median_ns': statistics.median(ordered),
            'p99_ns': ordered[math.ceil(.99 * len(ordered)) - 1],
            'p999_ns': ordered[math.ceil(.999 * len(ordered)) - 1],
            'max_ns': ordered[-1], 'negative_count': sum(value < 0 for value in values),
            'zero_count': sum(value == 0 for value in values)}


def validate_controlled_timing(directory, condition, run_id, bank_hash, wall_numbers, report):
    sidecar = read_json(directory / 'controlled-timing.json', CONTROLLED_CAPS['controlled-timing.json'])
    if not isinstance(sidecar, dict):
        raise ValueError('controlled timing sidecar must be an object')
    observed = condition in ('C', 'D')
    count = COUNTS['qualification'][1]
    expected = {'schema_version': 1, 'mode': CONTROLLED_MODE, 'adapter': 'standalone',
                'status': 'observed' if observed else 'not_observed',
                'profiling_enabled': condition in ('B', 'D'),
                'condition': condition, 'run_id': run_id, 'bank_sha256': bank_hash,
                'cpu_observer': observed, 'clock_source': 'linux_CLOCK_THREAD_CPUTIME_ID',
                'units': 'ns', 'clock_resolution': 'not_measured',
                'warmup': '128 iterations use the same actual CPU reads when enabled; warmup CPU values are validated but not retained',
                'measured_index': '4096 stage-local measured iterations 0..4095 separately for Control and Render',
                'observer_cost': 'wall bracket includes CPU syscalls plus observer timestamp validation and conversion; not bare syscall cost',
                'cpu_capacity_bytes': CPU_CAPACITY, 'cpu_touch_stride_bytes': 4096,
                'cpu_touch_stores': 33,
                'cpu_touch_method': 'volatile u64 at every 4096-byte buffer offset and final u64, outside timing; not a native RSS claim',
                'cpu_calibration_written': CALIBRATION if observed else 0,
                'cpu_control_written': count if observed else 0,
                'cpu_render_written': count if observed else 0,
                'order': ['calibration', 'control', 'render']}
    for key, value in expected.items():
        if type(sidecar.get(key)) is not type(value) or sidecar[key] != value:
            raise ValueError('controlled timing binding/count mismatch: ' + key)
    if type(report['footprint'].get('thread_cpu_buffer_bytes')) is not int or report['footprint']['thread_cpu_buffer_bytes'] != CPU_CAPACITY:
        raise ValueError('same preallocated CPU footprint mismatch')
    records = sidecar.get('files')
    if not isinstance(records, list) or len(records) != 1 or not isinstance(records[0], dict) or records[0].get('path') != 'thread-cpu.bin':
        raise ValueError('controlled timing raw manifest mismatch')
    record = records[0]
    path = directory / 'thread-cpu.bin'
    if path.is_symlink() or not path.is_file() or path.stat().st_size > CPU_CAPACITY:
        raise ValueError('invalid bounded CPU raw file')
    size = path.stat().st_size
    if (type(record.get('bytes')) is not int or record['bytes'] != size or record.get('sha256') != digest(path) or
            size != (CPU_CAPACITY if observed else 0)):
        raise ValueError('controlled timing exact raw count/hash mismatch')
    evidence = {'mode': CONTROLLED_MODE, 'adapter': 'standalone',
                'profiling_enabled': condition in ('B', 'D'),
                'cpu_observer': observed, 'cpu_status': 'observed' if observed else 'not_observed',
                'clock_source': sidecar['clock_source'], 'units': 'ns', 'clock_resolution': 'not_measured',
                'same_preallocated_cpu_capacity_bytes': CPU_CAPACITY,
                'sidecar_sha256': digest(directory / 'controlled-timing.json'), 'files': records,
                'bracket_order': 'wall_start_cpu_start_call_cpu_end_wall_end' if observed else 'wall_start_call_wall_end',
                'empty_bracket_subtracted': False, 'signed_differences_clamped': False,
                'retirement_or_scheduler_cause': 'not_inferred', 'task022_acceptance': 'not_established'}
    internal = (directory / 'internal.bin').read_bytes()
    if condition in ('B', 'D'):
        alignment = {}
        for scope, name, operation, frames, setup_count in ((0, 'render', 0, 256, 1), (1, 'control', 2, 0, 2)):
            rows = [struct.unpack_from('<QQQBBBBI', internal, offset)
                    for offset in range(0, len(internal), 32)
                    if internal[offset + 24] == scope]
            expected_stages = [0] * setup_count + [1] * 128 + [2] * count
            if len(rows) < len(expected_stages):
                raise ValueError('controlled internal call count incomplete: ' + name)
            if [row[5] for row in rows[:len(expected_stages)]] != expected_stages or any(row[5] != 3 for row in rows[len(expected_stages):]):
                raise ValueError('controlled internal stage/call alignment mismatch: ' + name)
            if any(row[4] != operation or row[7] != frames for row in rows[:len(expected_stages)]):
                raise ValueError('controlled internal operation/frame alignment mismatch: ' + name)
            measured = rows[setup_count + 128:setup_count + 128 + count]
            if [row[1] for row in measured] != list(range(setup_count + 128, setup_count + 128 + count)):
                raise ValueError('controlled internal measured sequence mismatch: ' + name)
            alignment[name] = {'scope': scope, 'operation': operation, 'frame_count': frames,
                               'setup_samples': setup_count, 'warmup_samples': 128,
                               'measured_samples': count, 'measured_stage': 2,
                               'first_measured_sequence': setup_count + 128,
                               'last_measured_sequence': setup_count + 128 + count - 1,
                               'mapping': 'measured ordinal i maps to first_measured_sequence+i'}
        evidence['internal_same_call_alignment'] = alignment
    else:
        if internal:
            raise ValueError('controlled profiling-off internal data must be empty')
        evidence['internal_same_call_alignment'] = 'profiling_disabled_not_observed'
    if not observed:
        # Empty payload is unavailable, not a valid zero-CPU observation.
        return evidence
    raw = path.read_bytes()
    values = struct.unpack('<' + 'Q' * (CALIBRATION + 2 * count), raw)
    if len(wall_numbers) != len(values) or any(type(value) is not int or value <= 0 for value in wall_numbers):
        raise ValueError('controlled timing paired wall count/value mismatch')
    scopes = {'calibration': (0, CALIBRATION), 'control': (CALIBRATION, CALIBRATION + count),
              'render': (CALIBRATION + count, CALIBRATION + 2 * count)}
    evidence['cpu_quantiles'] = {}
    evidence['signed_wall_minus_cpu_quantiles'] = {}
    for scope, (start, end) in scopes.items():
        cpu = values[start:end]
        # A non-decreasing CPU clock may legitimately have zero deltas.
        evidence['cpu_quantiles'][scope] = signed_quantiles(cpu)
        differences = [wall_numbers[index] - values[index] for index in range(start, end)]
        evidence['signed_wall_minus_cpu_quantiles'][scope] = signed_quantiles(differences)
    return evidence


def validate_artifacts(directory, condition, phase, run_id, bank_hash, target_arch=None, retain_diagnostic_wire=False, controlled_timing=False):
    warmup, count = COUNTS[phase]
    if controlled_timing and phase != 'qualification':
        raise ValueError('controlled timing is qualification-only')
    retain_diagnostic_wire = retain_diagnostic_wire or controlled_timing
    if retain_diagnostic_wire and phase != 'qualification':
        raise ValueError('retained diagnostic wire is qualification-only')
    artifact_caps = dict(CAPS, **WIRE_CAPS) if retain_diagnostic_wire else CAPS
    if controlled_timing:
        artifact_caps = dict(artifact_caps, **CONTROLLED_CAPS)
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError('invalid artifact directory')
    actual = {p.name for p in directory.iterdir()}
    if actual != set(artifact_caps):
        raise ValueError('unexpected/missing artifact file')
    for name, cap in artifact_caps.items():
        path = directory / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size > cap:
            raise ValueError('artifact size/type violation')
    report = read_json(directory / 'report.json', CAPS['report.json'])
    expected = {'schema_version': 1, 'status': 'complete', 'compiled_mode': 'ReleaseSafe', 'condition': condition,
                'phase': phase, 'run_id': run_id, 'warmup_iterations': warmup,
                'measured_iterations': count, 'clock_samples': CALIBRATION,
                'bank_sha256': bank_hash, 'measured_written': count, 'calibration_written': CALIBRATION}
    for key, value in expected.items():
        if report.get(key) != value or type(report.get(key)) is not type(value):
            raise ValueError('artifact binding/count mismatch: ' + key)
    if not isinstance(report.get('target_arch'), str) or not report['target_arch'] or (target_arch is not None and report['target_arch'] != target_arch):
        raise ValueError('compiled architecture mismatch')
    if not sha(report.get('semantic_sha256')):
        raise ValueError('missing complete semantic identity')
    cleanup = report.get('cleanup', {})
    if type(cleanup.get('sample_leases')) is not int or type(cleanup.get('live_instances')) is not int or cleanup.get('sample_leases') != 0 or cleanup.get('live_instances') != 0 or cleanup.get('verified') is not True:
        raise ValueError('cleanup not verified')
    # Internal timings are diagnostic and do not replace external samples.
    profiling = report.get('profiling', {})
    enabled = condition in ('B', 'D')
    if profiling.get('enabled') is not enabled:
        raise ValueError('profiling enabled binding mismatch')
    for scope in ('control', 'render', 'planner'):
        item = profiling.get(scope, {})
        if item.get('status') != ('valid' if enabled else 'disabled'):
            raise ValueError('profiling status invalid')
        if type(item.get('lost')) is not int or type(item.get('pending')) is not int or item.get('lost') != 0 or item.get('pending') != 0:
            raise ValueError('profiling loss/pending')
        if enabled and not positive_int(item.get('samples')):
            raise ValueError('profiling producer missing')
    retained = profiling.get('retained_samples')
    if not isinstance(retained, list) or len(retained) != 3 or any(type(n) is not int or n < 0 for n in retained):
        raise ValueError('invalid retained internal sample counts')
    for i, scope in enumerate(('render', 'control', 'planner')):
        if retained[i] != profiling[scope].get('samples'):
            raise ValueError('internal retained/sample mismatch')
    if (directory / 'internal.bin').stat().st_size != sum(retained) * 32:
        raise ValueError('internal exact byte count mismatch')
    if (directory / 'receipts.bin').stat().st_size == 0 or (directory / 'receipts.bin').stat().st_size % 128:
        raise ValueError('invalid actual receipt record length')
    counts, totals, maxima, operations = parse_internal((directory / 'internal.bin').read_bytes(), run_id)
    reported_ops = profiling.get('operation_counts')
    if not isinstance(reported_ops, list) or len(reported_ops) != 8 or any(type(n) is not int for n in reported_ops):
        raise ValueError('operation counts not typed')
    if counts != retained or reported_ops != operations:
        raise ValueError('internal derived count mismatch')
    for i, scope in enumerate(('render', 'control', 'planner')):
        if type(profiling[scope].get('total_nanos')) is not int or type(profiling[scope].get('max_nanos')) is not int or profiling[scope]['total_nanos'] != totals[i] or profiling[scope]['max_nanos'] != maxima[i]:
            raise ValueError('internal raw/summary sum or maximum mismatch')
    if enabled and not all(operations[i] > 0 for i in (5, 6, 7)):
        raise ValueError('actual planner operation coverage missing')
    footprints = report.get('footprint', {})
    for name in ('renderer', 'music_runtime', 'adapter', 'backend', 'timing_owner'):
        item = footprints.get(name, {})
        if not positive_int(item.get('size')) or not positive_int(item.get('alignment')):
            raise ValueError('missing fixed footprint')
    if footprints.get('duration_buffer_bytes') != 8 * (CALIBRATION + 2 * count) or footprints.get('internal_capacity_bytes') != CAPS['internal.bin'] or footprints.get('receipt_capacity_bytes') != CAPS['receipts.bin']:
        raise ValueError('fixed harness memory budget mismatch')
    allocation = report.get('allocation_measurement', {})
    allocation_keys = ('control_allocator_calls', 'control_allocator_calls_max',
                       'control_quanta_with_allocator_calls', 'render_allocator_calls',
                       'measured_start_live_bytes', 'measured_end_live_bytes', 'measured_max_live_bytes')
    if any(type(allocation.get(k)) is not int or allocation[k] < 0 for k in allocation_keys):
        raise ValueError('allocation producer missing')
    if allocation['render_allocator_calls'] != 0 or allocation.get('control_zero_allocation_required') is not False or allocation.get('calls_include_alloc_resize_remap_free') is not True:
        raise ValueError('allocation contract mismatch')
    if allocation.get('coverage') != 'only_requests_via_supplied_tracked_allocator_not_C_OS_or_other_allocators':
        raise ValueError('allocator coverage not explicit')
    trace = report.get('trace', {})
    if trace.get('observed') is not True or trace.get('counter_exhausted') is not False or trace.get('fresh_replay') != 'not_performed' or not sha(trace.get('sha256')):
        raise ValueError('trace observation missing or overstated')
    for name in ('inputs_dropped', 'schedule_dropped', 'observations_dropped'):
        if type(trace.get(name)) is not int or trace[name] != 0:
            raise ValueError('actual trace loss')
    for name in ('inputs', 'schedule'):
        if not positive_int(trace.get(name)):
            raise ValueError('actual trace producer missing')
    if (trace.get('replay_contract'), trace.get('live_capture')) not in (('existing_contract', 'not_applicable'), ('live_chronology_v1', 'unavailable')):
        raise ValueError('trace provenance mismatch')
    expected_requests = 1 + (warmup + count) // 128
    if report.get('committed_state_checks') != expected_requests or report.get('requests') != expected_requests or report.get('receipt_records') != 2 * expected_requests or (directory / 'receipts.bin').stat().st_size != 256 * expected_requests:
        raise ValueError('business receipt count mismatch')
    records = report.get('files', [])
    if len(records) != 3 or {x.get('path') for x in records} != set(CAPS) - {'report.json'}:
        raise ValueError('raw manifest mismatch')
    for item in records:
        path = directory / item['path']
        if item.get('bytes') != path.stat().st_size or item.get('sha256') != digest(path):
            raise ValueError('raw bytes/hash mismatch')
    raw = (directory / 'external.bin').read_bytes()
    if len(raw) != 8 * (CALIBRATION + 2 * count):
        raise ValueError('external sample count/length mismatch')
    numbers = struct.unpack('<' + 'Q' * (CALIBRATION + 2 * count), raw)
    summaries = {'clock': quantiles(numbers[:CALIBRATION]),
                 'control': quantiles(numbers[CALIBRATION:CALIBRATION + count]),
                 'render': quantiles(numbers[CALIBRATION + count:])}
    evidence = {'semantic_sha256': report['semantic_sha256'], 'quantiles': summaries,
                'report_sha256': digest(directory / 'report.json'),
                'files': records, 'footprint': footprints, 'profiling': profiling,
                'trace': trace, 'allocation_measurement': allocation}
    if retain_diagnostic_wire:
        evidence['diagnostic_wire'] = validate_diagnostic_wire(directory, report, warmup, count)
    if controlled_timing:
        evidence['controlled_timing'] = validate_controlled_timing(directory, condition, run_id, bank_hash, numbers, report)
    return evidence


def analyze(cells):
    if len(cells) != 16 or any(c.get('status') != 'valid' for c in cells):
        raise ValueError('cannot analyze incomplete/invalid formal set')
    pairs = []
    for block in range(4):
        by_condition = {c['condition']: c for c in cells[4 * block:4 * block + 4]}
        if tuple(c['condition'] for c in cells[4 * block:4 * block + 4]) != ORDER[block]:
            raise ValueError('fixed order mismatch')
        for effect, numerator, denominator in (('profiling_ungated', 'B', 'A'),
                                               ('profiling_gated', 'D', 'C'),
                                               ('gate_off', 'C', 'A'), ('gate_on', 'D', 'B')):
            for scope in ('control', 'render'):
                n = by_condition[numerator]['evidence']['quantiles'][scope]['p999_ns']
                d = by_condition[denominator]['evidence']['quantiles'][scope]['p999_ns']
                pairs.append({'block': block + 1, 'effect': effect, 'scope': scope,
                              'numerator_ns': n, 'denominator_ns': d, 'ratio': n / d, 'difference_us': (n - d) / 1000})
    effects = {}
    for effect in ('profiling_ungated', 'profiling_gated', 'gate_off', 'gate_on'):
        for scope in ('control', 'render'):
            ratios = [p['ratio'] for p in pairs if p['effect'] == effect and p['scope'] == scope]
            effects[effect + '/' + scope] = {'paired_ratios': ratios,
                'median_paired_ratio': statistics.median(ratios), 'min_ratio': min(ratios), 'max_ratio': max(ratios)}
    exceeded = any(100 * p['numerator_ns'] > 105 * p['denominator_ns'] for p in pairs if p['effect'].startswith('profiling_'))
    return {'diagnostic_status': 'threshold_exceeded' if exceeded else 'threshold_not_triggered',
            'task022_cost_status': 'open', 'native_status': 'not_qualified',
            'old_source_disabled_branch': 'not_measured', 'causal_precision': 'descriptive_only',
            'pairs': pairs, 'effects': effects}


def load_supervisor(root):
    spec = importlib.util.spec_from_file_location('sme_cost_custody', root / 'tools/sme/validate.py')
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--identity', required=True, type=Path)
    parser.add_argument('--exe', required=True, type=Path)
    parser.add_argument('--bank', required=True, type=Path)
    parser.add_argument('--plan', required=True, type=Path)
    parser.add_argument('--phase', choices=COUNTS, required=True)
    parser.add_argument('--out', required=True)
    parser.add_argument('--qualification-report', type=Path)
    parser.add_argument('--retain-diagnostic-wire', choices=('v1',),
                        help='opt-in qualification-only retained trace/allocator diagnostic; never formal acceptance')
    parser.add_argument('--controlled-timing', choices=('v1',),
                        help='qualification-only standalone profiling/CPU-observer 2x2; implies retained diagnostic wire')
    args = parser.parse_args(argv)
    if args.controlled_timing:
        if args.phase != 'qualification':
            parser.error('--controlled-timing is qualification-only; no formal successor')
        args.retain_diagnostic_wire = 'v1'
    if args.retain_diagnostic_wire and args.phase != 'qualification':
        parser.error('--retain-diagnostic-wire is qualification-only; no formal successor')
    if sys.platform != 'linux':
        parser.error('this preregistered diagnostic is Linux software-only')
    root = Path(__file__).resolve().parents[2]
    identity = read_json(args.identity, 16384)
    exe, bank, plan = args.exe.absolute(), args.bank.absolute(), args.plan.absolute()
    check_identity(root, identity, exe, bank, plan)
    if args.phase == 'formal':
        if args.qualification_report is None:
            parser.error('formal requires preserved same-identity qualification report')
        qualified = read_json(args.qualification_report, 1024 * 1024)
        if qualified.get('controlled_timing') is not None:
            raise ValueError('controlled timing qualification cannot authorize old formal gate cells')
        if qualified.get('retained_diagnostic_wire') is True:
            raise ValueError('retained-wire diagnostic does not authorize a formal successor')
        if qualified.get('identity') != identity or qualified.get('phase') != 'qualification' or qualified.get('status') != 'harness_valid':
            raise ValueError('qualification identity/status mismatch')
        if [c.get('condition') for c in qualified.get('cells', [])] != list('ABCD'):
            raise ValueError('qualification cells incomplete')
        previous_semantic = None
        for i, cell in enumerate(qualified['cells']):
            if cell.get('status') != 'valid' or cell.get('process', {}).get('status') != 'passed' or cell['process'].get('child_reaped') is not True or cell['process'].get('reader_joined') is not True or cell['process'].get('custody_unknown') is not False:
                raise ValueError('qualification process evidence incomplete')
            evidence = validate_artifacts(args.qualification_report.parent / ('cell-%02d-%s' % (i + 1, cell['condition'])) / 'artifacts', cell['condition'], 'qualification', i + 1, identity['bank_sha256'], identity['target_arch'])
            if evidence != cell.get('evidence') or (previous_semantic is not None and previous_semantic != evidence['semantic_sha256']):
                raise ValueError('qualification artifact evidence changed')
            previous_semantic = evidence['semantic_sha256']
    global CANCEL_REQUESTED
    CANCEL_REQUESTED = False
    signal.signal(signal.SIGINT, request_cancel)
    signal.signal(signal.SIGTERM, request_cancel)
    out = output_directory(root, args.out)
    supervisor = load_supervisor(root)
    scheduled = list('ABCD') if args.phase == 'qualification' else [c for row in ORDER for c in row]
    result = {'schema_version': 1, 'phase': args.phase, 'identity': identity,
              'status': 'running', 'task022_status': 'open', 'cells': [],
              'cpu': {'architecture': platform.machine(), 'processor': platform.processor(),
                      'logical_count': os.cpu_count()}, 'no_native_device': True}
    if args.retain_diagnostic_wire:
        result.update(retained_diagnostic_wire=True, diagnostic_only=True,
                      diagnostic_retention={'version': 'v1', 'status': 'pending',
                                            'not_task022_acceptance': True},
                      retirement_observations='not_inferred', fresh_replay='not_performed',
                      total_output_cap_bytes=WIRE_TOTAL_CAP, requested_allocator_limit_bytes=WIRE_ALLOCATOR_CAP)
    if args.controlled_timing:
        result['controlled_timing'] = {'mode': CONTROLLED_MODE, 'status': 'pending',
            'adapter': 'standalone', 'fixed_order': list('ABCD'),
            'axes': 'A=profile_off_cpu_off;B=profile_on_cpu_off;C=profile_off_cpu_on;D=profile_on_cpu_on',
            'empty_bracket_subtracted': False, 'signed_differences_clamped': False,
            'task022_acceptance': 'not_established'}
    report_path = out / 'run-report.json'
    atomic_json(report_path, result)
    semantic = None
    failed = False
    for index, condition in enumerate(scheduled):
        cell = {'ordinal': index + 1, 'condition': condition, 'status': 'not_run'}
        result['cells'].append(cell)
        if failed or CANCEL_REQUESTED:
            failed = True
            continue
        parent = out / ('cell-%02d-%s' % (index + 1, condition))
        parent.mkdir(exist_ok=False)
        cell.update(status='running', start_utc=datetime.now(timezone.utc).isoformat())
        atomic_json(report_path, result)
        try:
            check_identity(root, identity, exe, bank, plan)
            if shutil.disk_usage(out).free < (12 if args.retain_diagnostic_wire else 1) * 1024 ** 3:
                raise ValueError('insufficient predeclared free disk')
            command = [str(exe), '--condition', condition, '--phase', args.phase,
                       '--bank', str(bank), '--bank-sha256', identity['bank_sha256'],
                       '--out', str(parent / 'artifacts'), '--run-id', str(index + 1)]
            if args.retain_diagnostic_wire:
                retained_output_bytes(out)
                command.extend(('--retain-diagnostic-wire', 'v1'))
            if args.controlled_timing:
                command.extend(('--controlled-timing', 'v1'))
            cell['process'] = supervisor.run_check(command, parent,
                supervisor.child_environment(os.environ), 300, SUCCESS_STDOUT)
            cell['end_utc'] = datetime.now(timezone.utc).isoformat()
            check_identity(root, identity, exe, bank, plan)
            process = cell['process']
            if process['status'] != 'passed' or not process.get('child_reaped') or not process.get('reader_joined') or process.get('custody_unknown'):
                raise ValueError('child outcome or custody not verified')
            if CANCEL_REQUESTED:
                raise ValueError('cancel requested; current child reaped, no successor launched')
            evidence = validate_artifacts(parent / 'artifacts', condition, args.phase,
                                          index + 1, identity['bank_sha256'], identity['target_arch'],
                                          retain_diagnostic_wire=args.retain_diagnostic_wire,
                                          controlled_timing=args.controlled_timing)
            if args.retain_diagnostic_wire:
                cell['retained_output_bytes_observed'] = retained_output_bytes(out)
            if semantic is not None and semantic != evidence['semantic_sha256']:
                raise ValueError('semantic mismatch; no replacement run')
            semantic = evidence['semantic_sha256']
            cell.update(status='valid', evidence=evidence)
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
            # Retain original artifacts/process owner. Never launch a successor.
            cell.update(status='invalid', reason=type(error).__name__,
                        detail=str(error)[:512], end_utc=datetime.now(timezone.utc).isoformat())
            failed = True
        atomic_json(report_path, result)
    if args.retain_diagnostic_wire:
        try:
            result['retained_output_bytes_before_final_report'] = retained_output_bytes(out)
        except (OSError, ValueError) as error:
            failed = True
            result['output_budget_failure'] = str(error)[:512]
    if args.retain_diagnostic_wire:
        result['diagnostic_retention']['status'] = 'invalid' if failed else 'observations_valid'
    if args.controlled_timing:
        result['controlled_timing']['status'] = 'invalid' if failed else 'observations_valid'
    result['cancel_requested'] = CANCEL_REQUESTED
    result['status'] = 'invalid' if failed else ('harness_valid' if args.phase == 'qualification' else 'diagnostic_complete')
    if not failed and args.phase == 'formal':
        result['analysis'] = analyze(result['cells'])
    atomic_json(report_path, result)
    if args.retain_diagnostic_wire:
        try:
            retained_output_bytes(out)
        except (OSError, ValueError) as error:
            failed = True
            result['status'] = 'invalid'
            result['diagnostic_retention']['status'] = 'invalid'
            if args.controlled_timing:
                result['controlled_timing']['status'] = 'invalid'
            result['output_budget_failure'] = str(error)[:512]
            atomic_json(report_path, result)
    # Exceeding threshold fails this diagnostic, not a causal or full-product verdict.
    return 1 if failed or result.get('analysis', {}).get('diagnostic_status') == 'threshold_exceeded' else 0


if __name__ == '__main__':
    raise SystemExit(main())
