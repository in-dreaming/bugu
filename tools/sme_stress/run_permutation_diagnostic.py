#!/usr/bin/env python3
"""Pure, bounded evidence validation for the real output-permutation component.

Never starts a process or qualifies TASK022 performance. Source/ELF identities
are supplied by the independently supervised caller, not trusted from a child.
"""
from __future__ import annotations
import hashlib
import json
from pathlib import Path
import struct
import statistics

WARMUP = 128
MEASURED = 4096
ALLOCATION_BUDGET = 512 * 1024 * 1024
HEX = frozenset('0123456789abcdef')


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(value):
    return isinstance(value, str) and len(value) == 64 and set(value) <= HEX


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def reject_duplicates(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate JSON key')
        result[key] = value
    return result


def read_json(path):
    return json.loads(path.read_text('utf-8'), object_pairs_hook=reject_duplicates,
                      parse_constant=lambda _: (_ for _ in ()).throw(ValueError('nonfinite JSON')))


def exact_value(actual, expected):
    if type(actual) is not type(expected):
        return False
    if isinstance(expected, list):
        return len(actual) == len(expected) and all(exact_value(a,b) for a,b in zip(actual,expected))
    if isinstance(expected, dict):
        return set(actual) == set(expected) and all(exact_value(actual[k],v) for k,v in expected.items())
    return actual == expected


def expect(actual, expected, label):
    require(isinstance(actual, dict), label + ' object required')
    for key, value in expected.items():
        require(exact_value(actual.get(key), value),
                label + ': ' + key)


def quantiles(values):
    """Median plus nearest-rank tails, retaining signed/zero observations."""
    require(bool(values) and all(type(v) is int for v in values), 'integer observations')
    ordered = sorted(values)
    n = len(ordered)
    def rank(num, den):
        return ordered[max(0, (n * num + den - 1) // den - 1)]
    return dict(count=n, min=ordered[0], median=statistics.median(ordered), p99=rank(99, 100),
                p999=rank(999, 1000), max=ordered[-1])


def top_five(wall, cpu):
    return [dict(index=i, wall_ns=wall[i], cpu_ns=cpu[i], signed_wall_minus_cpu_ns=wall[i]-cpu[i])
            for i in sorted(range(len(wall)), key=lambda i: (-wall[i], i))[:5]]


def summarize_cells(cells):
    """Compare distributions only, never pair sample indices across processes."""
    require(isinstance(cells, list) and len(cells) == 4, 'exactly four cells')
    for cell, name, variant in zip(cells, 'ABCD', ('baseline', 'candidate', 'baseline', 'candidate')):
        expect(cell, dict(mode='timing', cell=name, variant=variant), 'fixed cell order')
    for key in ('input_sha256', 'output_sha256'):
        require(all(sha(c.get(key)) and c[key] == cells[0][key] for c in cells), 'identical workload: ' + key)
    for i, j in ((0, 2), (1, 3)):
        require(cells[i]['source_sha256'] == cells[j]['source_sha256'] and
                cells[i]['elf_sha256'] == cells[j]['elf_sha256'], 'same-variant identity repeat')
    comparisons = {}
    for label, numerator, denominator in (('B_over_A', 1, 0), ('D_over_C', 3, 2),
                                        ('C_over_A_repeatability', 2, 0), ('D_over_B_repeatability', 3, 1)):
        result = {}
        for clock in ('wall_ns', 'cpu_ns'):
            result[clock] = {key: (cells[numerator][clock][key] / cells[denominator][clock][key]
                                  if cells[denominator][clock][key] else None)
                             for key in ('median', 'p99', 'p999', 'max')}
        comparisons[label] = result
    return dict(schema_version=1, status='four_fixed_component_distributions_observed',
                comparisons=comparisons, cross_process_sample_pairing=False,
                calibration_subtracted=False, signed_gaps_clamped=False,
                timing_acceptance='not_evaluated', formal_five_percent_gate='unchanged_not_established',
                whole_runtime_conclusion='not_established', extra_runs=0)


def inventory(directory, caps):
    directory = Path(directory)
    require(directory.is_dir() and not directory.is_symlink(), 'ordinary artifact directory')
    require({p.name for p in directory.iterdir()} == set(caps), 'exact artifact inventory')
    result = {}
    for name, cap in caps.items():
        path = directory / name
        require(path.is_file() and not path.is_symlink() and path.stat().st_size <= cap,
                'artifact regular file/size: ' + name)
        result[name] = dict(bytes=path.stat().st_size, sha256=digest(path))
    return result


def bind_identity(source_sha256, variant, elf_sha256, cell, mode):
    require(sha(source_sha256) and sha(elf_sha256), 'external source/ELF SHA256 required')
    require(variant in ('baseline', 'candidate'), 'external variant')
    require(mode in ('equivalence', 'timing'), 'bounded diagnostic mode')
    if mode == 'timing':
        require(cell in ('A', 'B', 'C', 'D') and
                variant == ('baseline' if cell in ('A', 'C') else 'candidate'), 'fixed timing cell variant')
    else:
        require(cell is None, 'semantic mode has no timing cell')
    return dict(source_sha256=source_sha256, elf_sha256=elf_sha256, variant=variant, cell=cell, mode=mode)

PATTERNS = [0, 0x80000000, 0x3f800000, 0xbf800000, 0x7f7fffff, 0xff7fffff,
            0x00800000, 0x80800000, 1, 0x80000001, 0x007fffff, 0x807fffff,
            0x7f800000, 0xff800000, 0x7fc12345, 0xffc12345, 0x7f812345, 0xff812345]
CASE_COUNT = 42
OUTPUT_SAMPLES, SCRATCH_SAMPLES, PENDING_SAMPLES, SOURCE_SAMPLES = 4104, 8196, 8192, 2048
RECORD_BYTES = 64 + 4 * (OUTPUT_SAMPLES + SCRATCH_SAMPLES + PENDING_SAMPLES + 64 + SOURCE_SAMPLES) + 8
EQUIVALENCE_BYTES = 64 + CASE_COUNT * RECORD_BYTES
REPORT_KEYS = frozenset(('schema_version status mode case_count cases pattern_bits cartesian_pairs record_bytes '
    'equivalence_header_bytes warmup_iterations measured_iterations callback_count rendered_frames pending_len '
    'input_sha256 output_sha256 allocator_budget_bytes peak_allocator_bytes cleanup_live_bytes workers '
    'clock_resolution timing_wire files cleanup_render_calls pending_start quantum_frames clock_wall clock_cpu units observation_order').split())


def case_fact(i):
    require(type(i) is int and 0 <= i < CASE_COUNT, 'case ID')
    frames, ic, oc, alias, supply = 256, 2, 2, 0, 0
    if i < 28:
        frames = (0, 1, 127, 255, 256, 257, 1024)[i // 4]
        alias = (0, 0, 1, 2)[i % 4]
    elif i < 31:
        frames, ic = (1, 256, 1024)[i - 28], 6
    elif i == 31:
        oc = 1
    elif i in (32, 33):
        ic = oc = 6 if i == 32 else 8
    elif i in (37, 38):
        frames, alias = (1 if i == 37 else 4), 3
    elif i in (39, 40):
        frames, supply = (1025 if i == 39 else 2051), 1
    generated = ((frames + 1023) // 1024) * 1024 if supply else 0
    pending = (generated - frames) * ic if supply else 0
    return dict(id=i, frames=frames, input_channels=ic, output_channels=oc,
                alias=alias, supply=supply, permutation_count=1 if i == 41 else oc,
                callback_count=1, rendered_frames=generated,
                pending_start=(1024 * ic - pending) if pending else 0, pending_len=pending,
                swapped=(i < 28 and i % 4 == 1) or i == 35, dynamic=i in (35, 36, 41),
                permutation_count_one=i == 41)


def expected_mapping(i, fact):
    mapping = list(range(fact['output_channels'])) + [0] * (8 - fact['output_channels'])
    if (i < 28 and i % 4 == 1) or i == 35:
        mapping[:2] = [1, 0]
    return bytes(mapping)


def pending_input(fact):
    count, n = fact['input_channels'], fact['frames'] * fact['input_channels']
    values = []
    for i in range(PENDING_SAMPLES):
        frame, channel = divmod(i, count)
        index = frame % len(PATTERNS) if channel == 0 else (frame // len(PATTERNS) + channel - 1) % len(PATTERNS)
        values.append(PATTERNS[index] if i < n else 0x4e123456)
    return struct.pack('<' + 'I' * PENDING_SAMPLES, *values)


def parse_equivalence(raw, cases):
    require(len(raw) == EQUIVALENCE_BYTES, 'exact equivalence wire length')
    require(raw[:8] == b'PERMEQ01', 'equivalence magic')
    require(struct.unpack_from('<IIQ6I', raw, 8) == (1, CASE_COUNT, RECORD_BYTES,
            OUTPUT_SAMPLES, SCRATCH_SAMPLES, PENDING_SAMPLES, 64, 8, SOURCE_SAMPLES), 'equivalence header')
    require(raw[48:64] == bytes(16), 'header reserved')
    require(type(cases) is list and len(cases) == CASE_COUNT, 'exact cases')
    source = b''.join(struct.pack('<f', (i % 31 - 15) / 32.0) for i in range(SOURCE_SAMPLES))
    for i in range(CASE_COUNT):
        fact = case_fact(i)
        require(type(cases[i]) is dict and set(cases[i]) == set(fact), 'case schema')
        expect(cases[i], fact, 'canonical case ' + str(i))
        at = 64 + i * RECORD_BYTES
        expected = (fact['id'], fact['frames'], fact['input_channels'], fact['output_channels'],
                    fact['alias'], fact['supply'], fact['permutation_count'], 0,
                    fact['callback_count'], fact['rendered_frames'], fact['pending_start'], fact['pending_len'])
        require(struct.unpack_from('<8I4Q', raw, at) == expected, 'canonical wire case/state ' + str(i))
        start = at + 64
        require(struct.unpack_from('<I', raw, start)[0] == 0x4e123456 and
                struct.unpack_from('<I', raw, start + 4 * (OUTPUT_SAMPLES - 1))[0] == 0x4e123456,
                'output guard')
        start += OUTPUT_SAMPLES * 4
        for index in (0, 1, SCRATCH_SAMPLES - 2, SCRATCH_SAMPLES - 1):
            require(struct.unpack_from('<I', raw, start + index * 4)[0] == 0x4d654321, 'scratch guard')
        pending = start + 4 * SCRATCH_SAMPLES
        if fact['supply'] == 0:
            require(raw[pending:pending + 4 * PENDING_SAMPLES] == pending_input(fact), 'canonical special input PCM/pending guard')
        mapping = start + 4 * (SCRATCH_SAMPLES + PENDING_SAMPLES + 64)
        require(raw[mapping:mapping + 8] == expected_mapping(i, fact), 'mapping mutation/fallback')
        require(raw[mapping + 8:mapping + 8 + len(source)] == source, 'immutable source PCM')
    return dict(case_count=CASE_COUNT, wire_bytes=len(raw), wire_sha256=hashlib.sha256(raw).hexdigest(),
                canonical_cases=cases, special_float_comparison='old_new_bits_only_not_input_payload_preservation')


def validate_artifacts(directory, mode, source_sha256, variant, cell=None, elf_sha256=None):
    identity = bind_identity(source_sha256, variant, elf_sha256, cell, mode)
    directory = Path(directory)
    name = 'equivalence.bin' if mode == 'equivalence' else 'timing.bin'
    caps = {'report.json': 64 * 1024, name: 16 * 1024 * 1024 if mode == 'equivalence' else MEASURED * 16}
    before = inventory(directory, caps)
    report = read_json(directory / 'report.json')
    require(type(report) is dict and set(report) == REPORT_KEYS, 'exact report schema')
    expect(report, dict(schema_version=1, status='complete', mode=mode, pattern_bits=PATTERNS,
                       cartesian_pairs=324, record_bytes=RECORD_BYTES, equivalence_header_bytes=64,
                       allocator_budget_bytes=ALLOCATION_BUDGET, cleanup_live_bytes=0, workers=0, pending_start=0,
                       quantum_frames=1024 if mode == 'equivalence' else 256,
                       cleanup_render_calls=2 if mode == 'equivalence' else 0,
                       clock_resolution='not_measured',
                       clock_wall='linux_CLOCK_MONOTONIC' if mode == 'timing' else None,
                       clock_cpu='linux_CLOCK_THREAD_CPUTIME_ID' if mode == 'timing' else None,
                       units='ns' if mode == 'timing' else 'u32_bits',
                       observation_order='wall_start CPU_start call CPU_end wall_end' if mode == 'timing' else None,
                       timing_wire='4096 interleaved u64LE wall_ns,cpu_ns; no calibration subtraction'), 'report')
    require(type(report['peak_allocator_bytes']) is int and 0 < report['peak_allocator_bytes'] <= ALLOCATION_BUDGET,
            'requested allocation peak budget')
    require(report['files'] == [dict(path=name, **before[name])], 'raw file declaration')
    raw = (directory / name).read_bytes()
    result = dict(identity, artifact_inventory=before, peak_allocator_bytes=report['peak_allocator_bytes'],
                  cleanup_live_bytes=0, workers=0, process_exit_verified_by='external supervisor, not this parser')
    if mode == 'equivalence':
        expect(report, dict(case_count=CASE_COUNT, warmup_iterations=0, measured_iterations=0,
                           callback_count=0, rendered_frames=0, pending_len=0,
                           input_sha256=None, output_sha256=None), 'semantic summary')
        result.update(parse_equivalence(raw, report['cases']))
    else:
        expect(report, dict(case_count=0, cases=[], warmup_iterations=WARMUP, measured_iterations=MEASURED,
                           callback_count=WARMUP + MEASURED, rendered_frames=0, pending_len=0), 'timing summary')
        require(len(raw) == MEASURED * 16, 'exact timing wire')
        input_raw = b''.join(struct.pack('<f', (i % 31 - 15) / 32.0) for i in range(512))
        input_hash = hashlib.sha256(input_raw).hexdigest()
        output = hashlib.sha256()
        for _ in range(WARMUP + MEASURED):
            output.update(input_raw)
        expect(report, dict(input_sha256=input_hash, output_sha256=output.hexdigest()), 'actual finite workload digests')
        pairs = list(struct.iter_unpack('<QQ', raw))
        wall, cpu = [p[0] for p in pairs], [p[1] for p in pairs]
        result.update(input_sha256=input_hash, output_sha256=output.hexdigest(), measured=MEASURED,
                      warmup=WARMUP, wall_ns=quantiles(wall), cpu_ns=quantiles(cpu),
                      signed_wall_minus_cpu_ns=quantiles([a-b for a,b in pairs]), top_five=top_five(wall, cpu),
                      timing_acceptance='not_evaluated', raw_observer='wall_start CPU_start call CPU_end wall_end',
                      clock_resolution='not_measured', signed_gaps_clamped=False, calibration_subtracted=False)
    require(inventory(directory, caps) == before, 'artifacts changed during validation')
    return result


def compare_semantics(old_dir, new_dir):
    """Revalidate actual canonical bytes before old/new bit equality comparison."""
    old, new = Path(old_dir), Path(new_dir)
    checked = []
    for directory in (old, new):
        caps = {'report.json': 64 * 1024, 'equivalence.bin': 16 * 1024 * 1024}
        inv = inventory(directory, caps)
        report = read_json(directory / 'report.json')
        require(type(report) is dict and report.get('mode') == 'equivalence', 'equivalence report')
        raw = (directory / 'equivalence.bin').read_bytes()
        require(report.get('files') == [dict(path='equivalence.bin', **inv['equivalence.bin'])], 'comparison raw declaration')
        parse_equivalence(raw, report.get('cases'))
        require(inventory(directory, caps) == inv, 'comparison custody changed')
        checked.append((raw, report['cases']))
    require(checked[0] == checked[1], 'old/new canonical semantic bytes differ')
    return dict(status='bit_exact_equivalence', cases=CASE_COUNT, compared_bytes=len(checked[0][0]),
                wire_sha256=hashlib.sha256(checked[0][0]).hexdigest(), metadata_equal=True,
                resource_peak_equality_required=False, floating_point_tolerance_used=False)
