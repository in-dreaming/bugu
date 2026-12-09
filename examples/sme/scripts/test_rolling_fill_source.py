#!/usr/bin/env python3
"""Bounded source-only contract/mutation tests. No native/audio execution."""
import copy
import gzip
import hashlib
import json
import os
from pathlib import Path
import tempfile
import unittest
import verify_rolling_fill as verify

ROOT = Path(__file__).resolve().parent
SCRIPT = verify.load_json((ROOT / 'rolling-fill-v1.json').read_bytes())


def specimen(schema, root=None):
    """Schema-only type specimen, deliberately not a fabricated runtime bundle."""
    root = schema if root is None else root
    if '$ref' in schema:
        target = root
        for part in schema['$ref'][2:].split('/'):
            target = target[int(part)] if isinstance(target, list) else target[part]
        return specimen(target, root)
    if 'const' in schema:
        return copy.deepcopy(schema['const'])
    if 'enum' in schema:
        return copy.deepcopy(schema['enum'][0])
    if 'anyOf' in schema:
        return specimen(schema['anyOf'][0], root)
    kind = schema['type']
    if isinstance(kind, list):
        kind = next(k for k in kind if k != 'null')
    if kind == 'object':
        return {k: specimen(s, root) for k, s in schema['properties'].items()}
    if kind == 'array':
        return [specimen(schema['items'], root) for _ in range(max(1, schema.get('minItems', 0)))]
    if kind == 'boolean':
        return False
    if kind == 'null':
        return None
    if kind == 'string':
        return '0' * 64 if 'pattern' in schema else 'x'
    return schema.get('minimum', 0)


class SourceTests(unittest.TestCase):
    def test_shutdown_live_instances_matches_public_u64(self):
        # Scalar schema probe only; this is never a fabricated runtime result.
        schema = verify.load_json((ROOT / 'rolling-fill-report-schema-v1.json').read_bytes())
        count = schema['properties']['shutdown']['anyOf'][0]['properties']['live_instances']
        self.assertEqual(count, {'type': 'integer', 'minimum': 0, 'maximum': (1 << 64) - 1})
        for value in (0, 1 << 40, (1 << 64) - 1):
            verify.shared.check_schema(value, count)
        for value in (-1, 1 << 64, True):
            with self.assertRaises(ValueError):
                verify.shared.check_schema(value, count)
        driver = (verify.EXAMPLE / 'rolling_stream_offline_demo.zig').read_text()
        self.assertIn('shutdown: ?struct { sample_leases: u64, live_instances: u64 }', driver)

    def test_exact_script_and_project(self):
        project = verify.tomllib.loads((verify.EXAMPLE / 'rolling-fill-v1/project.toml').read_text())
        verify.validate_script(SCRIPT, project)
        self.assertEqual(SCRIPT['request_ids'], {'start':1, 'transition':2, 'pause':3, 'resume':4})

    def test_script_every_missing_or_changed_field(self):
        for field, value in SCRIPT.items():
            with self.subTest(field=field):
                changed = copy.deepcopy(SCRIPT)
                del changed[field]
                with self.assertRaises(ValueError):
                    verify.validate_script(changed)
                changed[field] = not value if type(value) is bool else True if type(value) is int else 'forged'
                with self.assertRaises(ValueError):
                    verify.validate_script(changed)
        changed = dict(SCRIPT, skip_admission=True)
        with self.assertRaises(ValueError):
            verify.validate_script(changed)

    def test_all_schema_fields_closed_and_typed(self):
        for name in ('rolling-fill-script-schema-v1.json', 'rolling-fill-report-schema-v1.json', 'rolling-fill-artifacts-schema-v1.json'):
            schema = verify.load_json((ROOT / name).read_bytes())
            value = specimen(schema)
            verify.shared.check_schema(value, schema)
            def walk(node, path=()):
                if isinstance(node, dict):
                    for key in node:
                        changed = copy.deepcopy(value)
                        target = changed
                        for p in path:
                            target = target[p]
                        del target[key]
                        with self.subTest(schema=name, missing=path+(key,)):
                            with self.assertRaises(ValueError):
                                verify.shared.check_schema(changed, schema)
                    changed = copy.deepcopy(value)
                    target = changed
                    for p in path:
                        target = target[p]
                    target['unknown_field'] = 1
                    with self.assertRaises(ValueError):
                        verify.shared.check_schema(changed, schema)
                    for key, child in node.items():
                        walk(child, path+(key,))
                elif isinstance(node, list):
                    for index, child in enumerate(node):
                        walk(child, path+(index,))
                elif type(node) is int:
                    changed = copy.deepcopy(value)
                    target = changed
                    for p in path[:-1]:
                        target = target[p]
                    target[path[-1]] = bool(node)
                    with self.assertRaises(ValueError):
                        verify.shared.check_schema(changed, schema)
            walk(value)

    def test_report_fields_match_driver(self):
        text = (verify.EXAMPLE / 'rolling_stream_offline_demo.zig').read_text()
        report = text.split('const Report = struct {',1)[1].split('\n};',1)[0]
        fields = set(verify.shared.re.findall(r'^    ([a-zA-Z_][a-zA-Z_0-9]*):', report, verify.shared.re.M))
        schema = verify.load_json((ROOT / 'rolling-fill-report-schema-v1.json').read_bytes())
        self.assertEqual(fields, set(schema['required']))
        self.assertEqual(fields, set(schema['properties']))

    def test_complete_added_example_source_budget(self):
        names = ('rolling-fill-v1.json','rolling-fill-script-schema-v1.json','rolling-fill-report-schema-v1.json','rolling-fill-artifacts-schema-v1.json','verify_rolling_fill.py','test_rolling_fill_source.py','test_rolling_fill_bundle.py')
        paths = [ROOT / n for n in names] + [verify.EXAMPLE / 'rolling_stream_offline_demo.zig']
        paths += [p for p in (verify.EXAMPLE / 'rolling-fill-v1').rglob('*') if p.is_file() and '__pycache__' not in p.parts]
        self.assertGreaterEqual(len(paths), 13)
        self.assertEqual(len(paths), len(set(paths)))
        self.assertTrue(all(not p.is_symlink() for p in paths))
        self.assertLessEqual(sum(p.stat().st_size for p in paths), 256*1024)

    def test_existing_packages_frozen(self):
        for name in ('package-manifest.json','resident-source-package-v1.json','stream-source-package-v1.json'):
            manifest = verify.load_json((verify.EXAMPLE / name).read_bytes())
            root = verify.EXAMPLE.parent.parent
            for row in manifest['files']:
                # Root integration glue is deliberately evolving for the new
                # task. Frozen prior example payload remains byte-for-byte.
                if not row['path'].startswith('examples/sme/'):
                    continue
                data = (root / row['path']).read_bytes()
                self.assertEqual(len(data), row['bytes'], row['path'])
                self.assertEqual(hashlib.sha256(data).hexdigest(), row['sha256'], row['path'])

    def test_duplicate_and_nonfinite_json_rejected(self):
        for text in ('{"a":1,"a":2}', '{"a":NaN}', '{"a":Infinity}'):
            with self.assertRaises(ValueError):
                verify.load_json(text)

    def test_bounded_single_gzip_member(self):
        good = gzip.compress(b'{}\n', mtime=0)
        self.assertEqual(verify.decode_trace(good), b'{}\n')
        bad = [good[:-1], good+b'x', good+good, good[:-8]+bytes([good[-8]^1])+good[-7:], gzip.compress(b'x'*(verify.MAX_TRACE_LINE+1),mtime=0)]
        for data in bad:
            with self.assertRaises(ValueError):
                verify.decode_trace(data)

    def test_bounded_file_reader_no_symlink_fifo_or_oversize(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root/'real').write_bytes(b'123')
            (root/'link').symlink_to(root/'real')
            os.mkfifo(root/'fifo')
            with verify.bundle_directory(root) as fd:
                self.assertEqual(verify.read_regular_at(fd, 'real', 3), b'123')
                for name, limit in (('real',2),('link',3),('fifo',3)):
                    with self.assertRaises((ValueError,OSError)):
                        verify.read_regular_at(fd,name,limit)

    def test_continuity_diagnostics_truth_table(self):
        # Predicate-only values, never a runtime success fixture. Normal trace
        # prefix consumption may make observation_complete false while leaving
        # diagnostics_complete true. Continuity must preserve false/false.
        state = {'diagnostics_complete':True, 'observation_complete':False,
                 'replay_unsupported':False, 'trace_inputs_dropped':0,
                 'trace_schedule_dropped':0, 'trace_counter_exhausted':False,
                 'dropped_observations':0, 'stream_fault_count':0,
                 'stream_fault':None, 'stream_fault_details_dropped':0,
                 'source_switch_count':0, 'degraded':False}
        for diagnostics in (False, True):
            for observation in (False, True):
                row = dict(state, diagnostics_complete=diagnostics, observation_complete=observation)
                with self.subTest(diagnostics=diagnostics, observation=observation):
                    self.assertEqual(verify.healthy_diagnostics(row), diagnostics)
                    self.assertEqual(verify.healthy_diagnostics(row, continuity=True), not diagnostics and not observation)
        incomplete = dict(state, diagnostics_complete=False)
        # The actual replay_unsupported flag is not rewritten or guessed.
        self.assertTrue(verify.healthy_diagnostics(dict(incomplete, replay_unsupported=True), continuity=True))
        for key, value in (('trace_inputs_dropped',1), ('trace_schedule_dropped',1),
                           ('trace_counter_exhausted',True), ('dropped_observations',1),
                           ('stream_fault_count',1), ('stream_fault',{}),
                           ('stream_fault_details_dropped',1), ('source_switch_count',1),
                           ('degraded',True)):
            with self.subTest(field=key):
                self.assertFalse(verify.healthy_diagnostics(dict(incomplete, **{key:value}), continuity=True))

    def test_fault_preserves_exact_original_commitment(self):
        # Public-value predicate only, not fabricated runtime evidence.
        final = {'rendering_segment':0, 'committed_state':verify.name_hash('explore'),
                 'committed_segment':verify.SEGMENTS[0]}
        verify.check_fault_commitment(final,SCRIPT,verify.SEGMENTS[0])
        for field, bad in (('committed_state',verify.name_hash('combat')),
                           ('committed_state',verify.name_hash('dialogue')),
                           ('committed_segment',verify.name_hash('combat-loop')),
                           ('committed_segment',verify.SEGMENTS[-1]),
                           ('rendering_segment',verify.SEGMENTS[1])):
            with self.subTest(field=field, value=bad):
                with self.assertRaises(ValueError):
                    verify.check_fault_commitment(dict(final, **{field:bad}),SCRIPT,verify.SEGMENTS[0])
        with self.assertRaises(ValueError):
            verify.check_fault_commitment(final,SCRIPT,verify.SEGMENTS[-1])

    def test_driver_pause_settlement_uses_actual_terminal(self):
        # Source regression only. Preserve the public distinction between an
        # executed pause request and its intentionally pending continuation.
        source = (verify.EXAMPLE / 'rolling_stream_offline_demo.zig').read_text()
        gate = 'if (pause_requested and report.pause == null and status.state == .paused) {'
        self.assertIn(gate, source)
        block = source.split(gate,1)[1].split('\n        }',1)[0]
        self.assertIn('try requireTerminal(session, pause_ticket.?, "executed", null);',block)
        self.assertIn('if (!status.pending) return error.MissingPausedFillContinuation;',block)
        self.assertLess(block.index('try requireTerminal'),block.index('report.pause ='))
        self.assertIn('state.state != .paused or !state.pending',source)
        self.assertIn('held_drain.queued_requests != 0 or held_drain.in_flight_requests != 0 or held_drain.pending_plans != 1',source)
        self.assertLess(source.index('held_drain.pending_plans != 1'),source.index('pause.resume_ticket = Ticket.from'))
        self.assertIn('if (final.pending or final.render_frame != script.total_frames',source)

    def test_paused_status_retains_pending_continuation(self):
        # Public-state predicate only; no synthetic runtime bundle is produced.
        state = {'render_frame':401152, 'state':'paused', 'pending':True,
                 'diagnostics_complete':False, 'observation_complete':False,
                 'replay_unsupported':False, 'trace_inputs_dropped':0,
                 'trace_schedule_dropped':0, 'trace_counter_exhausted':False,
                 'dropped_observations':0, 'stream_fault_count':0,
                 'stream_fault':None, 'stream_fault_details_dropped':0,
                 'source_switch_count':0, 'degraded':False}
        verify.check_paused_state(state, 401152)
        for field, bad in (('pending',False), ('pending',1), ('state','playing'),
                           ('render_frame',401408), ('diagnostics_complete',True),
                           ('observation_complete',True), ('stream_fault_count',1),
                           ('trace_inputs_dropped',1), ('degraded',True)):
            with self.subTest(field=field, value=bad):
                with self.assertRaises(ValueError):
                    verify.check_paused_state(dict(state, **{field:bad}),401152)
        missing = dict(state)
        del missing['pending']
        with self.assertRaises((ValueError,KeyError)):
            verify.check_paused_state(missing,401152)

    def test_pause_suffix_requires_both_actual_cancellations(self):
        # Small public phase-shape unit inputs, not report/bundle evidence.
        original = {'context':1, 'asset_generation':20, 'transport_epoch':1,
                    'plan_id':3, 'plan_epoch':1, 'phase_id':1,
                    'outcome':'executed', 'effective_frame':10}
        phases = [original] + [dict(original, phase_id=n, outcome='cancelled', effective_frame=20) for n in (2,3)]
        report = {'observed_segments':[{}, {'phase':original}], 'observed_phases':phases,
                  'pause':{'submitted_frame':20}}
        paused = dict(original, plan_id=4, effective_frame=30)
        verify.check_pause_suffix(report, paused)
        mutations = [lambda r:r['observed_phases'].pop(1),
                     lambda r:r['observed_phases'].pop(2),
                     lambda r:r['observed_phases'].reverse(),
                     lambda r:r['observed_phases'][1].update(outcome='executed'),
                     lambda r:r['observed_phases'][1].update(effective_frame=19),
                     lambda r:r['observed_phases'][2].update(effective_frame=31),
                     lambda r:r['observed_phases'][1].update(plan_epoch=2),
                     lambda r:r['observed_phases'].append(dict(original, phase_id=4, effective_frame=31))]
        for mutation in mutations:
            changed = copy.deepcopy(report)
            mutation(changed)
            with self.assertRaises(ValueError):
                verify.check_pause_suffix(changed, paused)

    def test_pcm_exact_silence_and_quantization(self):
        metrics = {'sample_count':4,'finite':True,'peak':0,'rms':0,'clipped_samples':0,'nonzero_samples':0,'non_silent':False}
        verify.check_metrics([0,0,0,0], metrics, 'held', silent=True)
        for key, bad in (('peak',1e-7),('nonzero_samples',1),('non_silent',True),('sample_count',3)):
            with self.assertRaises(ValueError):
                verify.check_metrics([0,0,0,0], dict(metrics, **{key:bad}), 'held', silent=True)
        with self.assertRaises(ValueError):
            verify.check_metrics([1,0,0,0], metrics, 'held', silent=True)


if __name__ == '__main__':
    unittest.main()
