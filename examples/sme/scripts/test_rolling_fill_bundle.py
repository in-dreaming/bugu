#!/usr/bin/env python3
"""Fail-closed mutations of a required real verified rolling-fill bundle.

Never fabricates a successful runtime fixture. Pass one actual bundle per case;
case-specific mutations are skipped when that observation is absent. All altered
artifacts are rehashed, so semantic tests cannot pass on outer hash checks alone.
"""
import argparse
import array
import copy
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile
import unittest
import wave
import verify_rolling_fill as verify

BASE = None


class BundleTests(unittest.TestCase):
    def setUp(self):
        if BASE is None:
            self.fail('A real bundle is required: use --bundle; synthetic fixtures are forbidden')
        self.temporary = tempfile.TemporaryDirectory(prefix='sme-rolling-fill-negative-')
        self.root = Path(self.temporary.name) / 'copy'
        shutil.copytree(BASE, self.root)
        self.report = verify.load_json((self.root/'report.json').read_bytes())
        self.manifest = verify.load_json((self.root/'artifacts.json').read_bytes())

    def tearDown(self):
        self.temporary.cleanup()

    def rehash(self):
        for row in self.report['artifacts']:
            data = (self.root/row['name']).read_bytes()
            row.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        (self.root/'report.json').write_text(json.dumps(self.report)+'\n')
        for row in self.manifest['files']:
            data = (self.root/row['name']).read_bytes()
            row.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
        self.manifest['listed_bytes'] = sum(row['bytes'] for row in self.manifest['files'])
        (self.root/'artifacts.json').write_text(json.dumps(self.manifest)+'\n')

    def reject(self):
        self.rehash()
        with self.assertRaises((ValueError,KeyError,TypeError,OSError,wave.Error)):
            verify.verify_bundle(self.root)

    def test_real_bundle(self):
        result = verify.verify_bundle(self.root)
        self.assertTrue(result['scenario_verified'])
        self.assertEqual(result['frames'], self.report['rendered_frames'])

    def test_strict_flag_cannot_accept_rolling_success(self):
        with self.assertRaises(ValueError):
            verify.verify_bundle(self.root, expect_strict_refusal=True)

    def test_schema_unknown_top_level(self):
        self.report['fabricated'] = True
        self.reject()

    def test_schema_unknown_nested(self):
        self.report['final_state']['fabricated'] = True
        self.reject()

    def test_schema_missing_top_level(self):
        del self.report['observed_phases']
        self.reject()

    def test_schema_missing_nested(self):
        del self.report['observed_segments'][0]['phase']['plan_epoch']
        self.reject()

    def test_boolean_is_not_frame(self):
        self.report['observed_segments'][0]['effective_frame'] = True
        self.reject()

    def test_forged_mode(self):
        self.report['selected_fill_mode'] = 'full_span'
        self.reject()

    def test_forged_health(self):
        self.report['healthy_playback'] = not self.report['healthy_playback']
        self.manifest['healthy_playback'] = self.report['healthy_playback']
        self.reject()

    def test_forged_result(self):
        self.report['result'] = 'verified_healthy' if self.report['case'] == 'undersupply' else 'verified_fault_termination'
        self.manifest['result'] = self.report['result']
        self.reject()

    def test_forged_scenario(self):
        self.report['scenario_verified'] = self.manifest['scenario_verified'] = False
        self.reject()

    def test_report_manifest_classification(self):
        self.manifest['healthy_playback'] = not self.manifest['healthy_playback']
        self.reject()

    def test_reordered_segments(self):
        self.report['observed_segments'].reverse()
        self.reject()

    def test_missing_segment(self):
        self.report['observed_segments'].pop()
        self.reject()

    def test_wrong_segment(self):
        self.report['observed_segments'][1]['segment'] = verify.SEGMENTS[-1]
        self.reject()

    def test_wrong_fill_duration(self):
        self.report['observed_segments'][1]['end_frame'] -= 256
        self.reject()

    def test_wrong_phase_identity(self):
        self.report['observed_segments'][0]['phase']['plan_id'] += 1
        self.reject()

    def test_wrong_phase_frame(self):
        self.report['observed_phases'][0]['effective_frame'] += 1
        self.reject()

    def test_duplicate_phase(self):
        self.report['observed_phases'].append(copy.deepcopy(self.report['observed_phases'][0]))
        self.reject()

    def test_missing_receipt(self):
        self.report['observed_receipts'].pop()
        self.reject()

    def test_receipt_terminal_forgery(self):
        next(r for r in self.report['observed_receipts'] if r['event']=='terminal')['terminal'] = 'unchanged'
        self.reject()

    def test_receipt_request_id_forgery(self):
        self.report['start_ticket']['request_id'] += 100
        self.reject()

    def test_receipt_accepted_position(self):
        next(r for r in self.report['observed_receipts'] if r['event']=='accepted')['accepted_control_tick'] += 1
        self.reject()

    def test_wrong_final_target(self):
        self.report['final_state']['committed_state'] = verify.name_hash('combat')
        self.reject()

    def test_wrong_final_frame(self):
        self.report['final_state']['render_frame'] -= 256
        self.reject()

    def test_hidden_fault(self):
        self.report['final_state']['stream_fault_count'] += 1
        self.reject()

    def test_trace_loss(self):
        self.report['trace']['inputs_dropped'] = 1
        self.reject()

    def test_public_status_loss(self):
        self.report['final_state']['trace_inputs_dropped'] = 1
        self.reject()

    def test_memory_peak(self):
        self.report['runtime_peak_observed_retained_bytes'] += 1
        self.reject()

    def test_memory_observation_removed(self):
        self.report['runtime_memory_observations'].pop()
        self.reject()

    def test_memory_unobserved_worker(self):
        self.report['runtime_memory_observations'][-1]['usage']['worker_allocations_unobserved'] = True
        self.reject()

    def test_memory_native_exceeds_service(self):
        self.report['runtime_memory_observations'][-1]['usage']['stream_native_bytes'] = 192*1024*1024+1
        self.reject()

    def test_memory_host_budget_forgery(self):
        self.report['host_allocator_reservation_bytes'] += 1
        self.reject()

    def test_memory_pcm_capacity(self):
        self.report['caller_pcm_capacity_bytes'] -= 8
        self.reject()

    def test_provider_live_leak(self):
        self.report['provider_counts']['live'] = 1
        self.reject()

    def test_provider_close_balance(self):
        self.report['provider_counts']['closed'] -= 1
        self.reject()

    def test_provider_failure_injection(self):
        self.report['provider_fail_open_call'] = 2
        self.reject()

    def test_provider_missing_destroy(self):
        self.report['provider_destroyed'] = False
        self.reject()

    def test_worker_cadence_count(self):
        self.report['worker_service_rounds'] += 1
        self.reject()

    def test_schedule_count_forgery(self):
        self.report['observed_executed_commands'] += 1
        self.reject()

    def test_schedule_paired_coverage_forgery(self):
        self.report['planned_execution_pairs'] += 1
        self.reject()

    def test_schedule_event_frame(self):
        next(r for r in self.report['observed_schedule'] if r['kind']=='executed')['executed_frame'] += 1
        self.reject()

    def test_duplicate_schedule_event(self):
        self.report['observed_schedule'].append(copy.deepcopy(self.report['observed_schedule'][0]))
        self.reject()

    def test_pcm_metric_forgery(self):
        self.report['metrics']['rms'] *= .5
        self.reject()

    def test_pcm_interval_count(self):
        self.report['observed_segments'][1]['metrics']['sample_count'] -= 2
        self.reject()

    def test_pcm_tail_frame_forgery(self):
        self.report['tail_pcm']['begin_frame'] -= 256
        self.reject()

    def test_mutated_fill_pcm_after_outer_rehash(self):
        with wave.open(str(self.root/'output.wav'),'rb') as wav:
            params = wav.getparams()
            samples = array.array('h',wav.readframes(wav.getnframes()))
        if sys.byteorder != 'little': samples.byteswap()
        segment = self.report['observed_segments'][1]
        for i in range(segment['effective_frame']*2,segment['end_frame']*2):
            samples[i] = 0
        # Whole-file summary updated to bypass the easy global comparison.
        self.report['metrics'].update(peak=max(abs(x) for x in samples)/32767,rms=(sum(x*x for x in samples)/len(samples))**.5/32767,nonzero_samples=sum(x!=0 for x in samples))
        if sys.byteorder != 'little': samples.byteswap()
        with wave.open(str(self.root/'output.wav'),'wb') as wav:
            wav.setparams(params)
            wav.writeframes(samples.tobytes())
        self.reject()

    def test_fault_boundary_forgery(self):
        if self.report['case'] != 'undersupply': self.skipTest('needs real undersupply bundle')
        self.report['fault_state']['stream_fault']['boundary_frame'] += 256
        self.reject()

    def test_fault_wrong_committed_segment(self):
        if self.report['case'] != 'undersupply': self.skipTest('needs real undersupply bundle')
        self.report['final_state']['committed_segment'] = verify.name_hash('combat-loop')
        self.reject()

    def test_fault_count_forgery(self):
        if self.report['case'] != 'undersupply': self.skipTest('needs real undersupply bundle')
        self.report['observed_stream_underruns'] = 0
        self.reject()

    def test_fault_worker_intervention(self):
        if self.report['case'] != 'undersupply': self.skipTest('needs real undersupply bundle')
        self.report['undersupply_begin_frame'] -= 256
        self.reject()

    def test_pause_hold_silence_forgery(self):
        if self.report['case'] != 'pause-resume': self.skipTest('needs real pause/resume bundle')
        self.report['pause']['held_pcm']['nonzero_samples'] = 1
        self.reject()

    def test_pause_hold_epoch_forgery(self):
        if self.report['case'] != 'pause-resume': self.skipTest('needs real pause/resume bundle')
        self.report['pause']['held_state']['transport_epoch'] += 1
        self.reject()

    def test_pause_exact_duration_forgery(self):
        if self.report['case'] != 'pause-resume': self.skipTest('needs real pause/resume bundle')
        self.report['observed_segments'][1]['end_frame'] += 256
        self.reject()

    def test_pause_stale_original_phase(self):
        if self.report['case'] != 'pause-resume': self.skipTest('needs real pause/resume bundle')
        phase = copy.deepcopy(self.report['observed_segments'][1]['phase'])
        phase['phase_id'] += 100
        phase['effective_frame'] = self.report['pause']['hold_end_frame']
        self.report['observed_phases'].append(phase)
        self.reject()

    def pause_statuses(self):
        if self.report['case'] != 'pause-resume':
            self.skipTest('requires real verified pause-resume bundle; use --require-case pause-resume')
        self.assertIsNotNone(self.report['pause'])
        return (self.report['pause']['paused_state'], self.report['pause']['held_state'], self.report['final_state'])

    def test_pause_pending_continuation_is_preserved(self):
        for index in (0,1):
            state = self.pause_statuses()[index]
            self.assertIs(state['pending'], True)
            with self.subTest(state=index, mutation='false'):
                state['pending'] = False
                self.reject()
            with self.subTest(state=index, mutation='missing'):
                del state['pending']
                self.reject()
            state['pending'] = True

    def test_final_target_cannot_remain_pending(self):
        self.assertIs(self.report['final_state']['pending'], False)
        self.report['final_state']['pending'] = True
        self.reject()

    def test_pause_public_incompleteness_is_preserved(self):
        for index in range(3):
            for field in ('diagnostics_complete', 'observation_complete'):
                state = self.pause_statuses()[index]
                self.assertIs(state[field], False)
                with self.subTest(state=index, field=field):
                    state[field] = True
                    self.reject()
                    state[field] = False

    def test_pause_incompleteness_cannot_hide_loss_or_fault(self):
        for index in range(3):
            for field, bad in (('trace_inputs_dropped',1), ('trace_schedule_dropped',1),
                               ('trace_counter_exhausted',True), ('dropped_observations',1),
                               ('stream_fault_count',1), ('stream_fault_details_dropped',1),
                               ('source_switch_count',1), ('degraded',True)):
                state = self.pause_statuses()[index]
                old = state[field]
                with self.subTest(state=index, field=field):
                    state[field] = bad
                    self.reject()
                    state[field] = old

    def test_normal_slow_cannot_claim_continuity_exception(self):
        if self.report['case'] not in ('normal','slow'):
            self.skipTest('requires real verified normal or slow bundle')
        self.report['final_state'].update(diagnostics_complete=False, observation_complete=False)
        self.reject()

    def test_pause_missing_original_suffix_cancellation(self):
        self.pause_statuses()
        original = self.report['observed_segments'][1]['phase']
        identity = ('context','asset_generation','transport_epoch','plan_id','plan_epoch')
        baseline = copy.deepcopy(self.report['observed_phases'])
        for phase_id in (2,3):
            with self.subTest(phase=phase_id):
                self.report['observed_phases'] = [p for p in baseline if not (p['phase_id'] == phase_id and all(p[k] == original[k] for k in identity))]
                self.assertEqual(len(self.report['observed_phases']), len(baseline)-1)
                self.reject()
        self.report['observed_phases'] = baseline

    def test_pause_cancelled_suffix_order(self):
        self.pause_statuses()
        original = self.report['observed_segments'][1]['phase']
        rows = self.report['observed_phases']
        indices = [i for i,p in enumerate(rows) if p['plan_id'] == original['plan_id'] and p['phase_id'] in (2,3)]
        self.assertEqual(len(indices),2)
        a,b = indices
        rows[a],rows[b] = rows[b],rows[a]
        self.reject()

    def test_pause_requires_executed_pause_and_resume_terminals(self):
        self.pause_statuses()
        baseline = copy.deepcopy(self.report['observed_receipts'])
        for name in ('pause_ticket','resume_ticket'):
            with self.subTest(ticket=name):
                self.report['observed_receipts'] = copy.deepcopy(baseline)
                ticket = self.report['pause'][name]
                terminal = next(r for r in self.report['observed_receipts'] if r['event']=='terminal' and r['ticket']==ticket)
                terminal.update(terminal='rejected', failure='cancelled', phase=None)
                self.reject()
        self.report['observed_receipts'] = baseline

    def test_pause_suffix_requires_actual_cancellation_trace(self):
        self.pause_statuses()
        original = self.report['observed_segments'][1]['phase']
        identity = ('context','asset_generation','transport_epoch','plan_id','plan_epoch')
        rows = self.trace_rows()
        matches = [r['record']['event'] for r in rows if r.get('kind')=='schedule' and 'event' in r['record']
                   and r['record']['event']['kind']=='cancel_effective' and r['record']['event']['phase_id']==2
                   and all(r['record']['event'][k]==original[k] for k in identity)]
        self.assertTrue(matches, 'real pause bundle must contain original phase2 cancellation trace')
        for event in matches:
            event['result'] = 'none'
        self.write_trace(rows)
        self.reject()

    def trace_rows(self):
        return [verify.load_json(line) for line in verify.decode_trace((self.root/'trace.jsonl.gz').read_bytes()).splitlines()]

    def write_trace(self, rows):
        logical = b'\n'.join(json.dumps(r,separators=(',',':')).encode() for r in rows)+b'\n'
        compressed = gzip.compress(logical,mtime=0)
        (self.root/'trace.jsonl.gz').write_bytes(compressed)
        self.report['trace'].update(compressed_bytes=len(compressed),serialized_bytes=len(logical))

    def test_trace_missing_row(self):
        rows = self.trace_rows()
        del rows[next(i for i,r in enumerate(rows) if r.get('kind')=='input')]
        self.write_trace(rows)
        self.reject()

    def test_trace_duplicate_ordinal(self):
        rows = self.trace_rows()
        next(r for r in rows if r.get('kind')=='input' and r['ordinal']==1)['ordinal'] = 0
        self.write_trace(rows)
        self.reject()

    def test_trace_unknown_nested_field(self):
        rows = self.trace_rows()
        next(r for r in rows if r.get('kind')=='input')['record']['position']['forged'] = 1
        self.write_trace(rows)
        self.reject()

    def test_trace_boolean_integer(self):
        rows = self.trace_rows()
        next(r for r in rows if r.get('kind')=='input')['record']['position']['control_tick'] = True
        self.write_trace(rows)
        self.reject()

    def test_trace_reversed_events(self):
        rows = self.trace_rows()
        events = [r for r in rows if r.get('kind')=='schedule' and r['record'].get('event',{}).get('kind') in ('planned','executed','rejected')]
        self.assertGreaterEqual(len(events),2)
        events[0]['record'],events[1]['record'] = events[1]['record'],events[0]['record']
        self.write_trace(rows)
        self.reject()

    def test_trace_forged_request_state(self):
        rows = self.trace_rows()
        request = next(r['record']['payload']['request'] for r in rows if r.get('kind')=='input' and 'request' in r['record']['payload'])
        request['payload']['set_state']['state'] = verify.name_hash('combat')
        self.write_trace(rows)
        self.reject()

    def test_trace_count_forgery(self):
        self.report['trace']['input_records'] += 1
        self.reject()

    def test_trace_allocation_forgery(self):
        self.report['trace']['copy_buffer_bytes'] += 1
        self.reject()

    def corrupt_gzip(self, mutate):
        path = self.root/'trace.jsonl.gz'
        content = mutate(path.read_bytes())
        path.write_bytes(content)
        self.report['trace']['compressed_bytes'] = len(content)
        self.reject()

    def test_gzip_checksum(self):
        self.corrupt_gzip(lambda d:d[:-8]+bytes([d[-8]^1])+d[-7:])

    def test_gzip_truncated(self):
        self.corrupt_gzip(lambda d:d[:-1])

    def test_gzip_multiple_members(self):
        self.corrupt_gzip(lambda d:d+gzip.compress(b'',mtime=0))

    def test_gzip_trailing_data(self):
        self.corrupt_gzip(lambda d:d+b'x')

    def test_gzip_line_limit(self):
        self.corrupt_gzip(lambda _:gzip.compress(b'x'*(verify.MAX_TRACE_LINE+1),mtime=0))

    def test_manifest_symlink(self):
        path = self.root/'artifacts.json'
        other = Path(self.temporary.name)/'external'
        path.rename(other)
        path.symlink_to(other)
        with self.assertRaises(OSError): verify.verify_bundle(self.root)

    def test_trace_fifo(self):
        path = self.root/'trace.jsonl.gz'
        path.unlink()
        os.mkfifo(path)
        with self.assertRaises(ValueError): verify.verify_bundle(self.root)

    def test_unlisted_file(self):
        (self.root/'extra').write_text('forged')
        with self.assertRaises(ValueError): verify.verify_bundle(self.root)

    def test_manifest_overflow(self):
        (self.root/'artifacts.json').write_bytes(b' ' * 8193)
        with self.assertRaises(ValueError): verify.verify_bundle(self.root)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bundle',required=True,type=Path)
    parser.add_argument('--require-case', choices=('normal','slow','undersupply','pause-resume'),
                        help='Reject a different baseline instead of skipping case-specific mutations')
    args, remaining = parser.parse_known_args()
    BASE = args.bundle
    checked = verify.verify_bundle(BASE)  # Require checked artifacts; never generate a baseline.
    verify.require(args.require_case is None or checked['case'] == args.require_case, 'real baseline does not match --require-case')
    unittest.main(argv=[sys.argv[0],*remaining])
