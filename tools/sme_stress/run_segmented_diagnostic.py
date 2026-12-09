#!/usr/bin/env python3
"""Read-only specialized validation for the standalone seven-slot diagnostic.

No benchmark, compiler, subprocess, source mutation, or formal-cost acceptance.
The integration owner supplies fixed-source process supervision and four cells.
"""
from __future__ import annotations
import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import struct

BASE_PATH = Path(__file__).with_name('run_cost_diagnostic.py')
BASE_SHA256 = 'a6868c08bb1260afa5a40015b67890ff5caf1cd9d15ed73dc219eb4bb343db5c'
if BASE_PATH.is_symlink() or hashlib.sha256(BASE_PATH.read_bytes()).hexdigest() != BASE_SHA256:
    raise ValueError('reviewed base validator changed')
_spec = importlib.util.spec_from_file_location('segmented_base_validation', BASE_PATH)
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)
MODE = 'standalone_profiler_segmented_observer_v1'
MEASURED = 4096
WARMUP = 128
CALIBRATION = 8192
CPU_BYTES = 8 * (CALIBRATION + 2 * MEASURED)
SEGMENT_CAPACITY = 1024 * 1024
HEADER_BYTES = 64
RECORD_BYTES = 200
SEGMENT_BYTES = HEADER_BYTES + MEASURED * RECORD_BYTES
SLOTS = ('outer_start_envelope', 'original_profile_end_observed', 'profile_publication_done',
         'accounting_before', 'accounting_after', 'conversion_loop_done', 'outer_return_envelope')
BASE_NAMES = frozenset(base.CAPS) | frozenset(base.WIRE_CAPS)
CAPS = dict(base.CAPS, **base.WIRE_CAPS, **{
    'thread-cpu.bin': CPU_BYTES, 'controlled-timing.json': 256 * 1024,
    'segmented-wire.bin': SEGMENT_CAPACITY, 'segmented-timing.json': 256 * 1024})


def require(ok, message):
    if not ok:
        raise ValueError(message)


def expect_fields(actual, expected, label):
    require(isinstance(actual, dict), label + ' must be an object')
    for key, value in expected.items():
        require(type(actual.get(key)) is type(value) and actual[key] == value,
                label + ' mismatch: ' + key)


def inventory(directory):
    require(directory.is_dir() and not directory.is_symlink(), 'ordinary artifact directory required')
    require({path.name for path in directory.iterdir()} == set(CAPS), 'exact complete artifact set')
    result = {}
    for name, cap in CAPS.items():
        path = directory / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= cap,
                'artifact type/size: ' + name)
        result[name] = {'bytes': path.stat().st_size, 'sha256': base.digest(path)}
    return result


class _BaseArtifactProjection:
    """Enumerate exactly seven already-checked real paths; never wrap contents.

    Full eleven-file inventory precedes this projection. Base validator sees
    original report/condition/raw bytes, not fabricated old controlled mode.
    """
    def __init__(self, root):
        self.root = root

    def is_symlink(self):
        return self.root.is_symlink()

    def is_dir(self):
        return self.root.is_dir()

    def iterdir(self):
        return iter(self.root / name for name in sorted(BASE_NAMES))

    def __truediv__(self, name):
        require(name in BASE_NAMES, 'base projection may only read declared real artifacts')
        return self.root / name


def check_single_manifest(sidecar, name, actual, label):
    files = sidecar.get('files')
    require(isinstance(files, list) and len(files) == 1 and isinstance(files[0], dict), label + ' file list')
    expect_fields(files[0], {'path': name, **actual[name]}, label + ' raw binding')


def internal_alignment(directory, profiling):
    raw = (directory / 'internal.bin').read_bytes()
    if not profiling:
        require(not raw, 'profiling-off must not contain internal samples')
        return {}, []
    alignment = {}
    render_measured = []
    # Base parser already verifies all scope sequences, run IDs, sums and loss.
    for scope, name, operation, frames, setup in ((0, 'render', 0, 256, 1), (1, 'control', 2, 0, 2)):
        rows = [struct.unpack_from('<QQQBBBBI', raw, at) for at in range(0, len(raw), 32)
                if raw[at + 24] == scope]
        stages = [0] * setup + [1] * WARMUP + [2] * MEASURED
        require(len(rows) >= len(stages), 'internal fixed call count: ' + name)
        require([row[5] for row in rows[:len(stages)]] == stages and
                all(row[5] == 3 for row in rows[len(stages):]), 'internal stage alignment: ' + name)
        require(all(row[4] == operation and row[7] == frames for row in rows[:len(stages)]),
                'internal operation/frame alignment: ' + name)
        measured = rows[setup + WARMUP:setup + WARMUP + MEASURED]
        require([row[1] for row in measured] == list(range(setup + WARMUP, setup + WARMUP + MEASURED)),
                'internal measured sequence alignment: ' + name)
        alignment[name] = {'scope': scope, 'operation': operation, 'frames': frames,
                           'stage': 2, 'count': MEASURED, 'first_sequence': setup + WARMUP,
                           'last_sequence': setup + WARMUP + MEASURED - 1}
        if scope == 0:
            render_measured = measured
    return alignment, render_measured


def validate_cpu(directory, actual, condition, run_id, bank_hash, report):
    sidecar = base.read_json(directory / 'controlled-timing.json', CAPS['controlled-timing.json'])
    expect_fields(sidecar, {
        'schema_version': 1, 'status': 'observed', 'mode': MODE, 'condition': condition,
        'run_id': run_id, 'bank_sha256': bank_hash, 'adapter': 'standalone',
        'profiling_enabled': condition in ('B', 'D'), 'cpu_observer': True,
        'clock_source': 'linux_CLOCK_THREAD_CPUTIME_ID', 'units': 'ns',
        'clock_resolution': 'not_measured', 'cpu_capacity_bytes': CPU_BYTES,
        'cpu_touch_stride_bytes': 4096, 'cpu_touch_stores': 33,
        'cpu_calibration_written': CALIBRATION, 'cpu_control_written': MEASURED,
        'cpu_render_written': MEASURED, 'order': ['calibration', 'control', 'render'],
    }, 'segmented outer CPU metadata')
    require(type(report['footprint'].get('thread_cpu_buffer_bytes')) is int and
            report['footprint']['thread_cpu_buffer_bytes'] == CPU_BYTES, 'equal allocated CPU buffer')
    check_single_manifest(sidecar, 'thread-cpu.bin', actual, 'outer CPU')
    require(actual['thread-cpu.bin']['bytes'] == CPU_BYTES, 'all four cells have full observed CPU raw')
    cpu = struct.unpack('<' + 'Q' * (CPU_BYTES // 8), (directory / 'thread-cpu.bin').read_bytes())
    wall = struct.unpack('<' + 'Q' * (CPU_BYTES // 8), (directory / 'external.bin').read_bytes())
    evidence = {'mode': MODE, 'all_cells_cpu_observed': True, 'profiling_enabled': condition in ('B', 'D'),
                'adapter': 'standalone', 'clock_source': sidecar['clock_source'], 'units': 'ns',
                'clock_resolution': 'not_measured', 'calibration_subtracted': False,
                'signed_differences_clamped': False, 'cpu_quantiles': {},
                'signed_wall_minus_cpu_quantiles': {}}
    for name, start, end in (('calibration', 0, CALIBRATION),
                             ('control', CALIBRATION, CALIBRATION + MEASURED),
                             ('render', CALIBRATION + MEASURED, CALIBRATION + 2 * MEASURED)):
        evidence['cpu_quantiles'][name] = base.signed_quantiles(cpu[start:end])
        evidence['signed_wall_minus_cpu_quantiles'][name] = base.signed_quantiles(
            [wall[index] - cpu[index] for index in range(start, end)])
    return evidence, wall[CALIBRATION + MEASURED:], cpu[CALIBRATION + MEASURED:]


def validate_segments(directory, actual, condition, run_id, bank_hash, report, render_internal, outer_wall, outer_cpu):
    enabled = condition in ('C', 'D')
    profiling = condition in ('B', 'D')
    mask = (127 if profiling else 121) if enabled else 0
    sidecar = base.read_json(directory / 'segmented-timing.json', CAPS['segmented-timing.json'])
    expect_fields(sidecar, {
        'schema_version': 1, 'status': 'observed' if enabled else 'not_observed',
        'mode': MODE, 'condition': condition, 'run_id': run_id, 'bank_sha256': bank_hash,
        'adapter': 'standalone', 'profiling_enabled': profiling, 'markers_enabled': enabled,
        'cpu_observer': True, 'buffer_capacity_bytes': SEGMENT_CAPACITY,
        'touch_stride_bytes': 4096, 'touch_stores': 257, 'header_bytes': HEADER_BYTES,
        'record_bytes': RECORD_BYTES, 'records': MEASURED if enabled else 0,
        'expected_measured': MEASURED, 'first_measured_render_ordinal': 129,
        'valid_mask': mask, 'observer_failure': None, 'slot_names': list(SLOTS),
        'clock_wall': 'linux_CLOCK_MONOTONIC_same_domain_as_metrics_Clock',
        'clock_cpu': 'linux_CLOCK_THREAD_CPUTIME_ID', 'units': 'ns', 'clock_precision': 'not_measured',
    }, 'segmented metadata')
    require(type(report['footprint'].get('segmented_buffer_bytes')) is int and
            report['footprint']['segmented_buffer_bytes'] == SEGMENT_CAPACITY,
            'all cells share actual one-MiB segmented buffer allocation')
    check_single_manifest(sidecar, 'segmented-wire.bin', actual, 'segmented')
    require(actual['segmented-wire.bin']['bytes'] == (SEGMENT_BYTES if enabled else 0),
            'exact segmented raw bytes; disabled is empty, not zero measurements')
    result = {'sidecar_sha256': actual['segmented-timing.json']['sha256'], 'mode': MODE,
              'markers_enabled': enabled, 'profiling_enabled': profiling,
              'status': 'observed' if enabled else 'not_observed',
              'records': MEASURED if enabled else 0, 'buffer_capacity_bytes': SEGMENT_CAPACITY,
              'raw_sha256': actual['segmented-wire.bin']['sha256'], 'slots': list(SLOTS),
              'absent_slots': [] if profiling else [1, 2],
              'marker_off_is_original_production_baseline': False,
              'outer_boundary_points': 'envelopes_not_actual_outer_timestamp_anchors',
              'original_inner_end_cpu_timestamp': 'not_recorded_not_inferred',
              'calibration_subtracted': False, 'signed_differences_clamped': False,
              'segmented_sum_equals_outer_duration': 'not_claimed',
              'scheduler_lock_or_retirement_cause': 'not_inferred'}
    if not enabled:
        result['absent_slots'] = list(range(7))
        return result
    raw = (directory / 'segmented-wire.bin').read_bytes()
    magic, version, record_size, count, header_run, flags, expected_count, reserved = struct.unpack_from('<8sIIQQQQ16s', raw)
    require((magic, version, record_size, count, header_run, flags, expected_count, reserved) ==
            (b'SMESEG01', 1, RECORD_BYTES, MEASURED, run_id, 1 | (int(profiling) << 1), MEASURED, bytes(16)),
            'exact segmented file header')
    require(len(outer_wall) == len(outer_cpu) == MEASURED, 'same-call outer observation counts')
    if profiling:
        require(len(render_internal) == MEASURED, 'inner profiler same-call sample count')
    active = [slot for slot in range(7) if mask & (1 << slot)]
    gaps = {(left, right): {'wall_lower': [], 'wall_upper': [], 'cpu': [], 'signed_lower': [], 'signed_upper': []}
            for left, right in zip(active, active[1:])}
    marker_widths = {slot: [] for slot in active}
    original_end_to_publication_lower, original_end_to_publication_upper = [], []
    prior_wall = prior_cpu = 0
    for index in range(MEASURED):
        at = HEADER_BYTES + index * RECORD_BYTES
        ordinal, original_end, actual_mask, stage_flags, record_reserved = struct.unpack_from('<QQIIQ', raw, at)
        require((ordinal, actual_mask, stage_flags, record_reserved) ==
                (129 + index, mask, 2 | (int(profiling) << 8), 0), 'record ordinal/stage/mask/reserved')
        points = [struct.unpack_from('<QQQ', raw, at + 32 + slot * 24) for slot in range(7)]
        for slot, (before, cpu, after) in enumerate(points):
            if slot not in active:
                require((before, cpu, after) == (0, 0, 0), 'absent slot must be exact zero wire, never a measurement')
                continue
            require(prior_wall <= before <= after and prior_cpu <= cpu, 'ordered nondecreasing clocks/slots/calls')
            prior_wall, prior_cpu = after, cpu
            marker_widths[slot].append(after - before)
        require(points[0][2] + outer_wall[index] <= points[6][0], 'outer wall duration must fit enclosing boundary points')
        require(outer_cpu[index] <= points[6][1] - points[0][1], 'outer CPU duration must fit CPU envelope')
        if profiling:
            inner = render_internal[index]
            require(inner[1] == ordinal and inner[3:8] == (0, 0, 2, 0, 256), 'original inner duration bound to actual call/scope/stage')
            require(original_end >= inner[2], 'original inner start cannot underflow')
            original_start = original_end - inner[2]
            require(points[0][2] <= original_start <= original_end <= points[1][0],
                    'original inner anchor/start must fall within the same call before after-end marker')
            original_end_to_publication_lower.append(points[2][0] - original_end)
            original_end_to_publication_upper.append(points[2][2] - original_end)
        else:
            require(original_end == 0, 'profiling-off original end must be absent, not fabricated')
        for (left, right), values in gaps.items():
            lower = points[right][0] - points[left][2]
            upper = points[right][2] - points[left][0]
            cpu = points[right][1] - points[left][1]
            values['wall_lower'].append(lower)
            values['wall_upper'].append(upper)
            values['cpu'].append(cpu)
            values['signed_lower'].append(lower - cpu)
            values['signed_upper'].append(upper - cpu)
    result['marker_wall_read_envelopes'] = {str(slot): base.signed_quantiles(values) for slot, values in marker_widths.items()}
    result['adjacent_slot_bounds'] = {str(left) + '->' + str(right): {
        name: base.signed_quantiles(values) for name, values in samples.items()}
        for (left, right), samples in gaps.items()}
    result['gap_interpretation'] = 'CPU sample lies between its two wall reads; signed interval bounds include observer overhead and may be negative'
    if profiling:
        result['original_inner_anchors_checked'] = MEASURED
        result['original_end_to_publication_wall_bounds'] = {
            'lower': base.signed_quantiles(original_end_to_publication_lower),
            'upper': base.signed_quantiles(original_end_to_publication_upper),
            'includes_after_end_marker_overhead': True}
    return result


def validate_artifacts(directory, condition, phase, run_id, bank_hash, target_arch=None):
    require(condition in 'ABCD' and len(condition) == 1 and phase == 'qualification',
            'fixed four-cell qualification only; no formal acceptance')
    actual = inventory(directory)
    evidence = base.validate_artifacts(_BaseArtifactProjection(directory), condition, phase,
                                       run_id, bank_hash, target_arch, retain_diagnostic_wire=True)
    report = base.read_json(directory / 'report.json', base.CAPS['report.json'])
    profiling = condition in ('B', 'D')
    alignment, render_internal = internal_alignment(directory, profiling)
    cpu, wall_render, cpu_render = validate_cpu(directory, actual, condition, run_id, bank_hash, report)
    segments = validate_segments(directory, actual, condition, run_id, bank_hash, report,
                                 render_internal, wall_render, cpu_render)
    evidence.update(specialized_mode=MODE, base_validator_sha256=BASE_SHA256,
                    base_artifact_projection=sorted(BASE_NAMES), original_controlled_mode_qualified=False,
                    complete_artifact_inventory=actual, internal_same_call_alignment=alignment,
                    outer_cpu=cpu, segmented_timing=segments, task022_acceptance='not_established')
    require(inventory(directory) == actual, 'artifact changed during read-only validation')
    return evidence


# The process owner can reuse the unchanged bounded inventory utility, not its
# old gate-condition matrix or formal threshold analyzer.
retained_output_bytes = base.retained_output_bytes


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', required=True, type=Path)
    parser.add_argument('--condition', required=True, choices=tuple('ABCD'))
    parser.add_argument('--run-id', required=True, type=int)
    parser.add_argument('--bank-sha256', required=True)
    parser.add_argument('--target-arch')
    args = parser.parse_args(argv)
    print(json.dumps(validate_artifacts(args.artifacts, args.condition, 'qualification',
                                        args.run_id, args.bank_sha256, args.target_arch), allow_nan=False))


if __name__ == '__main__':
    main()
