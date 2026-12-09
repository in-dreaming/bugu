"""Pure bounded parser/generator fixtures. No compilation or workload execution."""
import hashlib
import importlib.util
import json
from pathlib import Path
import struct
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
def load(name, file):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).with_name(file))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

m = load('segmented_validation_tests', 'run_segmented_diagnostic.py')
old_tests = load('segmented_original_fixture_helpers', 'test_cost_diagnostic.py')
generator = load('segmented_generator_tests', 'generate_segmented_overlay.py')


class SegmentedDiagnosticTests(unittest.TestCase):
    def fixture(self, directory, condition='D'):
        helper = old_tests.CostDiagnosticTests('runTest')
        report = helper.controlled_fixture(directory, condition)
        report['footprint'].update(segmented_buffer_bytes=m.SEGMENT_CAPACITY, peak_allocator_bytes=128 * 1024 * 1024)
        cpu = directory / 'thread-cpu.bin'
        cpu.write_bytes(struct.pack('<Q', 1001) * (m.CPU_BYTES // 8))
        side = json.loads((directory / 'controlled-timing.json').read_text())
        side.update(mode=m.MODE, status='observed', cpu_observer=True,
                    cpu_calibration_written=8192, cpu_control_written=4096, cpu_render_written=4096)
        side['files'] = [{'path': cpu.name, 'bytes': cpu.stat().st_size, 'sha256': m.base.digest(cpu)}]
        (directory / 'controlled-timing.json').write_text(json.dumps(side))
        enabled, profile = condition in ('C', 'D'), condition in ('B', 'D')
        raw = bytearray()
        if enabled:
            raw.extend(struct.pack('<8sIIQQQQ16s', b'SMESEG01', 1, 200, 4096, 1, 1 | (int(profile) << 1), 4096, bytes(16)))
            for index in range(4096):
                wall_origin, cpu_origin = 100000 + index * 10000, 100000 + index * 10000
                raw.extend(struct.pack('<QQIIQ', 129 + index, wall_origin + 50 if profile else 0,
                                       127 if profile else 121, 2 | (int(profile) << 8), 0))
                for slot in range(7):
                    if not profile and slot in (1, 2):
                        raw.extend(bytes(24))
                    else:
                        # CPU progresses faster than the local wall subintervals
                        # in this synthetic fixture to exercise signed bounds.
                        raw.extend(struct.pack('<QQQ', wall_origin + slot * 250,
                                               cpu_origin + slot * 1000, wall_origin + slot * 250 + 10))
        (directory / 'segmented-wire.bin').write_bytes(raw)
        metadata = dict(schema_version=1, status='observed' if enabled else 'not_observed',
                        mode=m.MODE, condition=condition, run_id=1, bank_sha256='b' * 64,
                        adapter='standalone', profiling_enabled=profile, markers_enabled=enabled,
                        cpu_observer=True, buffer_capacity_bytes=m.SEGMENT_CAPACITY,
                        touch_stride_bytes=4096, touch_stores=257, header_bytes=64, record_bytes=200,
                        records=4096 if enabled else 0, expected_measured=4096,
                        first_measured_render_ordinal=129, valid_mask=(127 if profile else 121) if enabled else 0,
                        observer_failure=None, slot_names=list(m.SLOTS),
                        clock_wall='linux_CLOCK_MONOTONIC_same_domain_as_metrics_Clock',
                        clock_cpu='linux_CLOCK_THREAD_CPUTIME_ID', units='ns', clock_precision='not_measured')
        (directory / 'segmented-timing.json').write_text(json.dumps(metadata))
        self.rehash_segmented(directory)
        (directory / 'report.json').write_text(json.dumps(report))
        return report

    def rehash_segmented(self, directory):
        path = directory / 'segmented-wire.bin'
        side = json.loads((directory / 'segmented-timing.json').read_text())
        side['files'] = [{'path': path.name, 'bytes': path.stat().st_size, 'sha256': m.base.digest(path)}]
        (directory / 'segmented-timing.json').write_text(json.dumps(side))

    def validate(self, directory, condition='D'):
        return m.validate_artifacts(directory, condition, 'qualification', 1, 'b' * 64)

    def corrupt(self, directory, offset, fmt, value):
        path = directory / 'segmented-wire.bin'
        raw = bytearray(path.read_bytes())
        struct.pack_into(fmt, raw, offset, value)
        path.write_bytes(raw)
        self.rehash_segmented(directory)

    def test_four_distinct_cells_all_cpu_on_and_profile_mask_correct(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for condition in 'ABCD':
                with self.subTest(condition=condition):
                    self.fixture(directory, condition)
                    evidence = self.validate(directory, condition)
                    self.assertTrue(evidence['outer_cpu']['all_cells_cpu_observed'])
                    self.assertEqual(condition in 'CD', evidence['segmented_timing']['markers_enabled'])
                    self.assertFalse(evidence['original_controlled_mode_qualified'])
                    self.assertEqual(11, len(evidence['complete_artifact_inventory']))

    def test_each_header_binding_is_exact(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for at, fmt, value in ((0, '<8s', b'WRONG001'), (8, '<I', 2), (12, '<I', 199),
                                    (16, '<Q', 4095), (24, '<Q', 2), (32, '<Q', 1),
                                    (40, '<Q', 4095), (48, '<Q', 1)):
                with self.subTest(offset=at):
                    self.fixture(directory)
                    self.corrupt(directory, at, fmt, value)
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_record_ordinal_mask_stage_and_reserved_are_exact(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for at, fmt, value in ((64, '<Q', 130), (80, '<I', 121), (84, '<I', 1), (88, '<Q', 1)):
                with self.subTest(offset=at):
                    self.fixture(directory)
                    self.corrupt(directory, at, fmt, value)
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_profile_off_missing_slots_are_not_valid_zero_measurements(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for at in (64 + 8, 64 + 32 + 24, 64 + 32 + 2 * 24):
                with self.subTest(offset=at):
                    self.fixture(directory, 'C')
                    self.corrupt(directory, at, '<Q', 1)
                    with self.assertRaises(ValueError):
                        self.validate(directory, 'C')

    def test_original_inner_end_must_be_inside_its_own_call(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for anchor in (0, 5, 99999, 100251, 110050):
                with self.subTest(anchor=anchor):
                    self.fixture(directory)
                    self.corrupt(directory, 72, '<Q', anchor)
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_clock_order_within_slots_and_across_calls(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for at, value in ((64 + 32 + 16, 99999), (64 + 32 + 3 * 24, 100000),
                              (64 + 32 + 3 * 24 + 8, 1), (64 + 200 + 32, 1)):
                with self.subTest(offset=at):
                    self.fixture(directory)
                    self.corrupt(directory, at, '<Q', value)
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_zero_clock_deltas_valid_and_signed_cross_clock_not_clamped(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            self.fixture(directory, 'C')
            path = directory / 'segmented-wire.bin'
            raw = bytearray(path.read_bytes())
            struct.pack_into('<QQQ', raw, 64 + 32 + 3 * 24, 100010, 100000, 100010)
            path.write_bytes(raw)
            self.rehash_segmented(directory)
            evidence = self.validate(directory, 'C')['segmented_timing']
            self.assertEqual(0, evidence['adjacent_slot_bounds']['0->3']['cpu']['min_ns'])
            self.assertLess(evidence['adjacent_slot_bounds']['3->4']['signed_lower']['min_ns'], 0)
            self.assertFalse(evidence['signed_differences_clamped'])
            self.assertEqual('not_claimed', evidence['segmented_sum_equals_outer_duration'])

    def test_outer_elapsed_values_must_fit_but_not_equal_marker_envelope(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for cpu in (False, True):
                with self.subTest(cpu=cpu):
                    report = self.fixture(directory)
                    name = 'thread-cpu.bin' if cpu else 'external.bin'
                    path = directory / name
                    raw = bytearray(path.read_bytes())
                    struct.pack_into('<Q', raw, (8192 + 4096) * 8, 50000)
                    path.write_bytes(raw)
                    if cpu:
                        side_path = directory / 'controlled-timing.json'
                        side = json.loads(side_path.read_text())
                        side['files'][0]['sha256'] = m.base.digest(path)
                        side_path.write_text(json.dumps(side))
                    else:
                        next(item for item in report['files'] if item['path'] == name)['sha256'] = m.base.digest(path)
                        (directory / 'report.json').write_text(json.dumps(report))
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_off_wire_must_be_empty_even_if_payload_is_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            self.fixture(directory, 'A')
            (directory / 'segmented-wire.bin').write_bytes(bytes(64))
            self.rehash_segmented(directory)
            with self.assertRaises(ValueError):
                self.validate(directory, 'A')

    def test_exact_length_hash_and_complete_directory_inventory(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for mutation in ('length', 'hash', 'extra'):
                with self.subTest(mutation=mutation):
                    self.fixture(directory)
                    path = directory / 'segmented-wire.bin'
                    if mutation == 'length':
                        path.write_bytes(path.read_bytes()[:-1]);self.rehash_segmented(directory)
                    elif mutation == 'hash':
                        raw = bytearray(path.read_bytes());raw[0] ^= 1;path.write_bytes(raw)
                    else:
                        (directory / 'unvalidated.bin').write_bytes(b'x')
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_old_semantic_lifecycle_checks_are_not_hidden_by_projection(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            report = self.fixture(directory)
            report['cleanup']['sample_leases'] = 1
            (directory / 'report.json').write_text(json.dumps(report))
            with self.assertRaises(ValueError):
                self.validate(directory)

    def test_inner_stage_alignment_is_same_call_not_array_guess(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            report = self.fixture(directory)
            path = directory / 'internal.bin'
            raw = bytearray(path.read_bytes());raw[129 * 32 + 26] = 1;path.write_bytes(raw)
            old_tests.CostDiagnosticTests('runTest').summarize_fixture_internal(directory, report)
            (directory / 'report.json').write_text(json.dumps(report))
            with self.assertRaises(ValueError):
                self.validate(directory)

    def test_new_mode_all_cpu_on_and_sidecar_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for name, key, value in (('controlled-timing.json', 'mode', 'standalone_profiler_cpu_observer_v1'),
                                     ('controlled-timing.json', 'cpu_observer', False),
                                     ('segmented-timing.json', 'markers_enabled', False),
                                     ('segmented-timing.json', 'observer_failure', 'clock_failure')):
                with self.subTest(key=key):
                    self.fixture(directory)
                    path = directory / name;side = json.loads(path.read_text());side[key] = value;path.write_text(json.dumps(side))
                    with self.assertRaises(ValueError):
                        self.validate(directory)

    def test_malformed_sidecar_and_formal_mode_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for name in ('segmented-timing.json', 'controlled-timing.json'):
                self.fixture(directory)
                (directory / name).write_text('null')
                with self.assertRaises(ValueError):
                    self.validate(directory)
            with self.assertRaises(ValueError):
                m.validate_artifacts(directory, 'D', 'formal', 1, 'b' * 64)

    def test_generator_unique_rewrites_and_unchanged_uninstrumented_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            source, output = Path(tmp) / 'source', Path(tmp) / 'copy'
            names = list(generator.PINNED) + [generator.PROBE, generator.OBSERVER, 'src/runtime/runtime.zig']
            for name in names:
                path = source / name;path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes((ROOT / name).read_bytes() if name in generator.PINNED else b'// synthetic uninstrumented copy\n')
            facts = {name: generator.identity(source / name) for name in names}
            result = generator.generate(source, output, facts, True)
            self.assertEqual(3, result['generated_diff'].count('--- production/'))
            self.assertEqual(2, len(result['instrumented_production_copies']))
            self.assertEqual((source / 'src/runtime/runtime.zig').read_bytes(), (output / 'src/runtime/runtime.zig').read_bytes())
            self.assertEqual(facts, {name: generator.identity(source / name) for name in names})
            self.assertEqual(1, (output / 'src/music/stress_profiling.zig').read_text().count('segmented.profileEnd(end_ns);'))
            self.assertEqual(1, (output / 'src/device/device.zig').read_text().count('segmented.mark(.accounting_before);'))
            self.assertEqual(1, (output / 'build_support/sme_tasks/task-022.zon').read_text().count('tools/sme_stress/segmented_cost_probe.zig'))
            self.assertEqual(1, (output / 'src/music/stress_profiling.zig').read_text().count('segmented.mark(.profile_published);'))
            self.assertEqual(1, (output / 'src/device/device.zig').read_text().count('segmented.mark(.accounting_after);'))
            self.assertEqual(1, (output / 'src/device/device.zig').read_text().count('segmented.mark(.conversion_done);'))
            disabled = Path(tmp) / 'copy-disabled'
            off = generator.generate(source, disabled, facts, False)
            self.assertEqual({key: value for key, value in result['files'].items() if key != generator.OPTIONS},
                             {key: value for key, value in off['files'].items() if key != generator.OPTIONS})
            self.assertNotEqual(result['files'][generator.OPTIONS], off['files'][generator.OPTIONS])

    def test_generator_wrong_pinned_sha_rejected(self):
        for name in generator.PINNED:
            with self.subTest(name=name), self.assertRaises(ValueError):
                generator.rewritten(name, (ROOT / name).read_bytes() + b'\n')

    def test_generator_once_rejects_missing_or_duplicate_insertion(self):
        self.assertEqual('before NEW after', generator.once('before OLD after', 'OLD', 'NEW'))
        for value in ('nothing', 'OLD OLD'):
            with self.subTest(value=value), self.assertRaises(ValueError):
                generator.once(value, 'OLD', 'NEW')


if __name__ == '__main__':
    unittest.main()
