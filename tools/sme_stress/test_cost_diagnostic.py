"""Pure parser/analysis tests. Never launches the benchmark or compiler."""
import copy
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('cost_diagnostic', Path(__file__).with_name('run_cost_diagnostic.py'))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


class CostDiagnosticTests(unittest.TestCase):
    def cells(self):
        return [dict(status='valid', condition=c, evidence={'quantiles': {
            s: {'p999_ns': 1000} for s in ('control', 'render')}})
            for row in m.ORDER for c in row]

    def test_williams_positions_and_directed_pairs(self):
        for i in range(4):
            self.assertEqual(set('ABCD'), {row[i] for row in m.ORDER})
        pairs = [(a, b) for row in m.ORDER for a, b in zip(row, row[1:])]
        self.assertEqual(12, len(set(pairs)))

    def test_nearest_rank_not_interpolated_or_pooled(self):
        q = m.quantiles(list(range(1, 32769)))
        self.assertEqual(32736, q['p999_ns'])
        self.assertEqual(32768, q['max_ns'])
        with self.assertRaises(ValueError):
            m.quantiles([1, 0, 2])

    def test_one_adverse_pair_not_erased_by_median(self):
        cells = self.cells()
        for cell in cells[:4]:
            if cell['condition'] == 'B':
                cell['evidence']['quantiles']['render']['p999_ns'] = 2000
        result = m.analyze(cells)
        self.assertEqual('threshold_exceeded', result['diagnostic_status'])
        self.assertEqual(1, result['effects']['profiling_ungated/render']['median_paired_ratio'])
        self.assertEqual('open', result['task022_cost_status'])

    def test_below_threshold_is_not_task_pass(self):
        result = m.analyze(self.cells())
        self.assertEqual('threshold_not_triggered', result['diagnostic_status'])
        self.assertEqual('not_qualified', result['native_status'])
        self.assertEqual('not_measured', result['old_source_disabled_branch'])

    def test_exact_threshold_uses_integer_comparison(self):
        cells = self.cells()
        for cell in cells:
            if cell['condition'] in ('B', 'D'):
                cell['evidence']['quantiles']['render']['p999_ns'] = 1050
        self.assertEqual('threshold_not_triggered', m.analyze(cells)['diagnostic_status'])
        cells[1]['evidence']['quantiles']['render']['p999_ns'] = 1051
        self.assertEqual('threshold_exceeded', m.analyze(cells)['diagnostic_status'])

    def test_missing_wrong_order_or_invalid_cell_refused(self):
        cells = self.cells()
        with self.assertRaises(ValueError):
            m.analyze(cells[:-1])
        cells[0], cells[1] = cells[1], cells[0]
        with self.assertRaises(ValueError):
            m.analyze(cells)
        cells = self.cells()
        cells[0]['status'] = 'invalid'
        with self.assertRaises(ValueError):
            m.analyze(cells)

    def fixture(self, directory):
        count = m.COUNTS['qualification'][1]
        (directory / 'external.bin').write_bytes(struct.pack('<Q', 1000) * (m.CALIBRATION + 2 * count))
        (directory / 'internal.bin').write_bytes(b'')
        (directory / 'receipts.bin').write_bytes(bytes(256 * (1 + (128 + count) // 128)))
        report = dict(schema_version=1, status='complete', compiled_mode='ReleaseSafe', target_arch='x86_64', condition='A', phase='qualification',
                      run_id=1, warmup_iterations=128, measured_iterations=count,
                      clock_samples=m.CALIBRATION, measured_written=count,
                      calibration_written=m.CALIBRATION, bank_sha256='b' * 64,
                      semantic_sha256='c' * 64,
                      cleanup=dict(verified=True, sample_leases=0, live_instances=0),
                      profiling={k: dict(status='disabled', samples=0, lost=0, pending=0, total_nanos=0, max_nanos=0)
                                 for k in ('render', 'control', 'planner')},
                      footprint={k: dict(size=64, alignment=8)
                                 for k in ('renderer', 'music_runtime', 'adapter', 'backend', 'timing_owner')})
        report['profiling']['enabled'] = False
        report['profiling']['retained_samples'] = [0, 0, 0]
        report['profiling']['operation_counts'] = [0] * 8
        report['requests'] = 1 + (128 + count) // 128
        report['receipt_records'] = 2 * report['requests']
        report['committed_state_checks'] = report['requests']
        report['footprint'].update(duration_buffer_bytes=8 * (m.CALIBRATION + 2 * count),
                                   internal_capacity_bytes=8 * 1024 * 1024, receipt_capacity_bytes=4 * 1024 * 1024)
        report['allocation_measurement'] = dict(control_allocator_calls=0, control_allocator_calls_max=0,
            control_quanta_with_allocator_calls=0, render_allocator_calls=0, measured_start_live_bytes=1000,
            measured_end_live_bytes=1000, measured_max_live_bytes=1000, control_zero_allocation_required=False,
            calls_include_alloc_resize_remap_free=True,
            coverage='only_requests_via_supplied_tracked_allocator_not_C_OS_or_other_allocators')
        report['trace'] = dict(observed=True, counter_exhausted=False, fresh_replay='not_performed',
            sha256='d' * 64, inputs=100, schedule=100, inputs_dropped=0, schedule_dropped=0,
            observations_dropped=0, replay_contract='existing_contract', live_capture='not_applicable')
        report['files'] = [dict(path=name, bytes=(directory / name).stat().st_size,
                                sha256=m.digest(directory / name))
                           for name in ('external.bin', 'internal.bin', 'receipts.bin')]
        return report

    def validate(self, directory, report):
        (directory / 'report.json').write_text(json.dumps(report))
        return m.validate_artifacts(directory, 'A', 'qualification', 1, 'b' * 64)

    def wire_fixture(self, directory):
        report = self.fixture(directory)
        trace = (struct.pack('<HBBIQII', 1, 1, 0, 0xffffffff, 0, 1, 0) + b'x' +
                 struct.pack('<HBBIQII', 1, 2, 0, 0xffffffff, 0, 1, 0) + b'y')
        (directory / 'trace-wire.bin').write_bytes(trace)
        allocations = b''.join(struct.pack('<HBBIQQ', 1, 1 if i < 128 else 2, 0,
                              i if i < 128 else i - 128, 3 if i == 128 else 0, 0)
                               for i in range(128 + 4096))
        (directory / 'allocator-wire.bin').write_bytes(allocations)
        report['trace'].update(inputs=1, schedule=1,
                               sha256=hashlib.sha256(b'inputxschedule' + b'y').hexdigest())
        report['footprint'].update(retained_trace_capacity_bytes=8 * 1024 * 1024,
                                   allocation_delta_capacity_bytes=1024 * 1024,
                                   allocation_budget_bytes=512 * 1024 * 1024,
                                   peak_allocator_bytes=1024 * 1024)
        report['allocation_measurement'].update(control_allocator_calls=3,
                                                control_allocator_calls_max=3,
                                                control_quanta_with_allocator_calls=1)
        self.write_wire_sidecar(directory)
        return report

    def write_wire_sidecar(self, directory, **changes):
        value = dict(schema_version=1, status='complete', trace_records=2,
                     trace_sha256=hashlib.sha256(b'inputxschedule' + b'y').hexdigest(),
                     allocation_records=128 + 4096, trace_capacity_bytes=8 * 1024 * 1024,
                     allocation_capacity_bytes=1024 * 1024, allocation_budget_bytes=512 * 1024 * 1024,
                     allocator_budget_exhausted=False,
                     files=[dict(path=name, bytes=(directory / name).stat().st_size,
                                 sha256=m.digest(directory / name))
                            for name in ('trace-wire.bin', 'allocator-wire.bin')])
        value.update(changes)
        (directory / 'diagnostic-wire.json').write_text(json.dumps(value))

    def validate_wire(self, directory, report):
        (directory / 'report.json').write_text(json.dumps(report))
        return m.validate_artifacts(directory, 'A', 'qualification', 1, 'b' * 64,
                                    retain_diagnostic_wire=True)

    def test_retained_wire_reconstructs_digest_and_allocator_deltas(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            result = self.validate_wire(directory, report)['diagnostic_wire']
            self.assertEqual(report['trace']['sha256'], result['reconstructed_trace_sha256'])
            self.assertEqual(3, result['derived_measured_allocation']['control_allocator_calls'])
            self.assertEqual('not_inferred', result['retirement_observations'])

    def test_retained_wire_not_silently_accepted_by_default(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            with self.assertRaises(ValueError):
                self.validate(directory, report)

    def test_retained_trace_ordinal_gap_rejected_even_with_fresh_file_hash(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            raw = bytearray((directory / 'trace-wire.bin').read_bytes())
            struct.pack_into('<Q', raw, 8, 1)
            (directory / 'trace-wire.bin').write_bytes(raw)
            self.write_wire_sidecar(directory)
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)

    def test_retained_trace_payload_digest_is_reconstructed(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            raw = bytearray((directory / 'trace-wire.bin').read_bytes())
            raw[24] = ord('z')
            (directory / 'trace-wire.bin').write_bytes(raw)
            self.write_wire_sidecar(directory)
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)

    def test_retained_allocator_raw_summary_disagreement_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            report['allocation_measurement']['control_allocator_calls'] = 4
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)

    def test_retained_allocator_duplicate_quantum_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            raw = bytearray((directory / 'allocator-wire.bin').read_bytes())
            struct.pack_into('<I', raw, 129 * 24 + 4, 0)
            (directory / 'allocator-wire.bin').write_bytes(raw)
            self.write_wire_sidecar(directory)
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)

    def test_retained_allocator_exhaustion_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.wire_fixture(directory)
            self.write_wire_sidecar(directory, allocator_budget_exhausted=True)
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)
            for malformed in ([], None, 'not an object'):
                with self.subTest(sidecar=malformed):
                    (directory / 'diagnostic-wire.json').write_text(json.dumps(malformed))
                    with self.assertRaises(ValueError):
                        self.validate_wire(directory, report)

    def test_retained_formal_rejected_before_missing_input_io(self):
        with self.assertRaises(SystemExit) as failure:
            m.main(['--identity', 'missing', '--exe', 'missing', '--bank', 'missing',
                    '--plan', 'missing', '--phase', 'formal', '--out', 'unused',
                    '--retain-diagnostic-wire', 'v1'])
        self.assertEqual(2, failure.exception.code)

    def controlled_fixture(self, directory, condition='C'):
        report = self.wire_fixture(directory)
        report['condition'] = condition
        report['footprint']['thread_cpu_buffer_bytes'] = m.CPU_CAPACITY
        observed = condition in ('C', 'D')
        raw = struct.pack('<Q', 1001) * (m.CALIBRATION + 2 * 4096) if observed else b''
        (directory / 'thread-cpu.bin').write_bytes(raw)
        self.write_controlled_sidecar(directory, condition)
        if condition in ('B', 'D'):
            rows = []
            for scope, operation, frames, setup_count in ((0, 0, 256, 1), (1, 2, 0, 2)):
                stages = [0] * setup_count + [1] * 128 + [2] * 4096
                rows.extend(struct.pack('<QQQBBBBI', 1, sequence, 10, scope, operation, stage, 0, frames)
                            for sequence, stage in enumerate(stages))
            rows.extend(struct.pack('<QQQBBBBI', 1, i, 10, 2, 5 + i, 0, 0, 0) for i in range(3))
            (directory / 'internal.bin').write_bytes(b''.join(rows))
            self.summarize_fixture_internal(directory, report)
        return report

    def summarize_fixture_internal(self, directory, report):
        raw = (directory / 'internal.bin').read_bytes()
        counts, totals, maxima, operations = [0] * 3, [0] * 3, [0] * 3, [0] * 8
        for offset in range(0, len(raw), 32):
            _, _, nanos, scope, operation, _, _, _ = struct.unpack_from('<QQQBBBBI', raw, offset)
            counts[scope] += 1
            totals[scope] += nanos
            maxima[scope] = max(maxima[scope], nanos)
            operations[operation] += 1
        report['profiling']['enabled'] = True
        report['profiling']['retained_samples'] = counts
        report['profiling']['operation_counts'] = operations
        for scope, name in enumerate(('render', 'control', 'planner')):
            report['profiling'][name].update(status='valid', samples=counts[scope], total_nanos=totals[scope], max_nanos=maxima[scope])
        for record in report['files']:
            if record['path'] == 'internal.bin':
                record.update(bytes=len(raw), sha256=m.digest(directory / 'internal.bin'))

    def write_controlled_sidecar(self, directory, condition='C', **changes):
        observed = condition in ('C', 'D')
        value = dict(schema_version=1, mode=m.CONTROLLED_MODE, adapter='standalone',
                     status='observed' if observed else 'not_observed', profiling_enabled=condition in ('B', 'D'),
                     condition=condition, run_id=1, bank_sha256='b' * 64,
                     cpu_observer=observed, clock_source='linux_CLOCK_THREAD_CPUTIME_ID',
                     units='ns', clock_resolution='not_measured',
                     warmup='128 iterations use the same actual CPU reads when enabled; warmup CPU values are validated but not retained',
                     measured_index='4096 stage-local measured iterations 0..4095 separately for Control and Render',
                     observer_cost='wall bracket includes CPU syscalls plus observer timestamp validation and conversion; not bare syscall cost',
                     cpu_capacity_bytes=m.CPU_CAPACITY, cpu_touch_stride_bytes=4096, cpu_touch_stores=33,
                     cpu_touch_method='volatile u64 at every 4096-byte buffer offset and final u64, outside timing; not a native RSS claim',
                     cpu_calibration_written=8192 if observed else 0,
                     cpu_control_written=4096 if observed else 0,
                     cpu_render_written=4096 if observed else 0,
                     order=['calibration', 'control', 'render'],
                     files=[dict(path='thread-cpu.bin', bytes=(directory / 'thread-cpu.bin').stat().st_size,
                                 sha256=m.digest(directory / 'thread-cpu.bin'))])
        value.update(changes)
        (directory / 'controlled-timing.json').write_text(json.dumps(value))

    def validate_controlled(self, directory, report):
        (directory / 'report.json').write_text(json.dumps(report))
        return m.validate_artifacts(directory, report['condition'], 'qualification', 1, 'b' * 64,
                                    controlled_timing=True)

    def test_controlled_cpu_signed_difference_not_clamped_or_subtracted(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory)
            result = self.validate_controlled(directory, report)['controlled_timing']
            for scope, count in (('calibration', 8192), ('control', 4096), ('render', 4096)):
                q = result['signed_wall_minus_cpu_quantiles'][scope]
                self.assertEqual(-1, q['min_ns'])
                self.assertEqual(-1, q['max_ns'])
                self.assertEqual(count, q['negative_count'])
            self.assertFalse(result['empty_bracket_subtracted'])
            self.assertFalse(result['signed_differences_clamped'])

    def test_controlled_cpu_off_is_unobserved_not_zero_measurement(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory, 'A')
            result = self.validate_controlled(directory, report)['controlled_timing']
            self.assertEqual('not_observed', result['cpu_status'])
            self.assertNotIn('cpu_quantiles', result)
            self.assertNotIn('signed_wall_minus_cpu_quantiles', result)
            with self.assertRaises(ValueError):
                self.validate_wire(directory, report)

    def test_controlled_cpu_off_nonempty_even_all_zero_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory, 'A')
            (directory / 'thread-cpu.bin').write_bytes(bytes(m.CPU_CAPACITY))
            self.write_controlled_sidecar(directory, 'A')
            with self.assertRaises(ValueError):
                self.validate_controlled(directory, report)

    def test_controlled_cpu_counts_and_partial_raw_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory)
            for key in ('cpu_calibration_written', 'cpu_control_written', 'cpu_render_written'):
                with self.subTest(key=key):
                    self.write_controlled_sidecar(directory, **{key: 1})
                    with self.assertRaises(ValueError):
                        self.validate_controlled(directory, report)
            (directory / 'thread-cpu.bin').write_bytes(bytes(m.CPU_CAPACITY - 1))
            self.write_controlled_sidecar(directory)
            with self.assertRaises(ValueError):
                self.validate_controlled(directory, report)

        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory, 'D')
            alignment = self.validate_controlled(directory, report)['controlled_timing']['internal_same_call_alignment']
            self.assertEqual(129, alignment['render']['first_measured_sequence'])
            self.assertEqual(4225, alignment['control']['last_measured_sequence'])
            for mutation in ('stage', 'count', 'sequence'):
                with self.subTest(internal=mutation):
                    report = self.controlled_fixture(directory, 'D')
                    raw = bytearray((directory / 'internal.bin').read_bytes())
                    if mutation == 'stage':
                        raw[129 * 32 + 26] = 1
                    elif mutation == 'count':
                        del raw[4224 * 32:4225 * 32]
                    else:
                        struct.pack_into('<Q', raw, 129 * 32 + 8, 130)
                    (directory / 'internal.bin').write_bytes(raw)
                    self.summarize_fixture_internal(directory, report)
                    with self.assertRaises(ValueError):
                        self.validate_controlled(directory, report)

    def test_controlled_cpu_mode_source_and_identity_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory)
            for key, value in (('mode', 'old_gate_2x2'), ('clock_source', 'wall_clock'),
                               ('adapter', 'gated'), ('run_id', 2), ('bank_sha256', 'f' * 64),
                               ('cpu_observer', False), ('status', 'not_observed'),
                               ('profiling_enabled', True), ('cpu_touch_stores', 0)):
                with self.subTest(key=key):
                    self.write_controlled_sidecar(directory, **{key: value})
                    with self.assertRaises(ValueError):
                        self.validate_controlled(directory, report)

    def test_controlled_cpu_bad_sidecar_top_level_rejected(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory)
            for value in (None, [], 'not an object'):
                with self.subTest(value=value):
                    (directory / 'controlled-timing.json').write_text(json.dumps(value))
                    with self.assertRaises(ValueError):
                        self.validate_controlled(directory, report)

    def test_controlled_cpu_capacity_and_zero_delta_semantics(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.controlled_fixture(directory)
            self.write_controlled_sidecar(directory, cpu_capacity_bytes=0)
            with self.assertRaises(ValueError):
                self.validate_controlled(directory, report)
            (directory / 'thread-cpu.bin').write_bytes(bytes(m.CPU_CAPACITY))
            self.write_controlled_sidecar(directory)
            result = self.validate_controlled(directory, report)['controlled_timing']
            self.assertEqual('observed', result['cpu_status'])
            self.assertEqual(4096, result['cpu_quantiles']['render']['zero_count'])

    def test_controlled_formal_refused_before_input_io(self):
        with self.assertRaises(SystemExit) as failure:
            m.main(['--identity', 'missing', '--exe', 'missing', '--bank', 'missing',
                    '--plan', 'missing', '--phase', 'formal', '--out', 'unused',
                    '--controlled-timing', 'v1'])
        self.assertEqual(2, failure.exception.code)

    def test_artifact_binding_and_exact_raw_count(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.fixture(directory)
            evidence = self.validate(directory, report)
            self.assertEqual(4096, evidence['quantiles']['render']['count'])
            report['run_id'] = 2
            with self.assertRaises(ValueError):
                self.validate(directory, report)

    def test_partial_cleanup_loss_or_clock_zero_not_pass(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            base = self.fixture(directory)
            for mutate in (lambda r: r['cleanup'].update(verified=False),
                           lambda r: r.update(measured_written=4095),
                           lambda r: r['profiling']['render'].update(lost=1),
                           lambda r: r['cleanup'].update(sample_leases=False)):
                report = copy.deepcopy(base)
                mutate(report)
                with self.assertRaises(ValueError):
                    self.validate(directory, report)
            raw = bytearray((directory / 'external.bin').read_bytes())
            raw[-8:] = bytes(8)
            (directory / 'external.bin').write_bytes(raw)
            base['files'][0]['sha256'] = m.digest(directory / 'external.bin')
            with self.assertRaises(ValueError):
                self.validate(directory, base)

    def test_truthful_trace_and_allocation_evidence_required(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            base = self.fixture(directory)
            mutations = (lambda r: r.update(compiled_mode='Debug'),
                lambda r: r['trace'].update(observed=False),
                lambda r: r['trace'].update(inputs_dropped=1),
                lambda r: r['trace'].update(fresh_replay='passed'),
                lambda r: r['trace'].update(live_capture='captured'),
                lambda r: r['allocation_measurement'].update(render_allocator_calls=1),
                lambda r: r['footprint'].update(internal_capacity_bytes=1),
                lambda r: r.update(requests=1))
            for mutate in mutations:
                report = copy.deepcopy(base)
                mutate(report)
                with self.assertRaises(ValueError):
                    self.validate(directory, report)
            base['allocation_measurement'].update(control_allocator_calls=5, control_allocator_calls_max=1,
                control_quanta_with_allocator_calls=5)
            self.validate(directory, base)  # Legal Control allocation is reported, not prohibited.

    def test_internal_samples_independently_derive_counts_totals_and_categories(self):
        rows = [(1, 0, 100, 0, 0, 2, 0, 256), (1, 0, 200, 1, 2, 2, 0, 0),
                (1, 0, 300, 2, 5, 0, 0, 0), (1, 1, 300, 2, 6, 2, 0, 0),
                (1, 2, 300, 2, 7, 2, 0, 0)]
        raw = b''.join(struct.pack('<QQQBBBBI', *r) for r in rows)
        counts, totals, maxima, ops = m.parse_internal(raw, 1)
        self.assertEqual([1, 1, 3], counts)
        self.assertEqual([100, 200, 900], totals)
        self.assertEqual([100, 200, 300], maxima)
        self.assertEqual([1, 0, 1, 0, 0, 1, 1, 1], ops)
        for broken in (raw[:-1], struct.pack('<QQQBBBBI', 1, 0, 10, 0, 5, 2, 0, 256),
                       struct.pack('<QQQBBBBI', 1, 1, 10, 0, 0, 2, 0, 256),
                       struct.pack('<QQQBBBBI', 2, 0, 10, 0, 0, 2, 0, 256)):
            with self.assertRaises(ValueError):
                m.parse_internal(broken, 1)
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.fixture(directory)
            report['condition'] = 'B'
            report['profiling']['enabled'] = True
            report['profiling']['retained_samples'] = counts
            report['profiling']['operation_counts'] = ops
            for i, scope in enumerate(('render', 'control', 'planner')):
                report['profiling'][scope].update(status='valid', samples=counts[i], total_nanos=totals[i], max_nanos=maxima[i])
            (directory / 'internal.bin').write_bytes(raw)
            report['files'][1].update(bytes=len(raw), sha256=m.digest(directory / 'internal.bin'))
            (directory / 'report.json').write_text(json.dumps(report))
            m.validate_artifacts(directory, 'B', 'qualification', 1, 'b' * 64)
            report['profiling']['planner']['total_nanos'] += 1
            (directory / 'report.json').write_text(json.dumps(report))
            with self.assertRaises(ValueError):
                m.validate_artifacts(directory, 'B', 'qualification', 1, 'b' * 64)

    def test_duplicate_json_symlink_and_extra_file_refused(self):
        with tempfile.TemporaryDirectory() as td:
            directory = Path(td)
            report = self.fixture(directory)
            (directory / 'report.json').write_text('{"x":1,"x":2}')
            with self.assertRaises(ValueError):
                m.read_json(directory / 'report.json', 1024)
            (directory / 'extra.bin').write_bytes(b'')
            with self.assertRaises(ValueError):
                self.validate(directory, report)
            (directory / 'extra.bin').unlink()
            (directory / 'receipts.bin').unlink()
            (directory / 'receipts.bin').symlink_to(directory / 'internal.bin')
            with self.assertRaises(ValueError):
                self.validate(directory, report)

    def test_new_output_only_and_no_traversal(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            m.output_directory(root, 'zig-out/sme-cost-diagnostic/one')
            for name in ('zig-out/sme-cost-diagnostic/one', '../escape', '/tmp/escape'):
                with self.assertRaises(ValueError):
                    m.output_directory(root, name)


if __name__ == '__main__':
    unittest.main()
