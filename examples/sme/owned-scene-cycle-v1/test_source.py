"""Finite four-state source contract, not a substitute for compiler/runtime admission."""
import copy
import os
from pathlib import Path
import tempfile
import unittest
import materialize as m

class SourceTests(unittest.TestCase):
    def setUp(self):
        self.checked = m.verify_source()
        self.project = copy.deepcopy(self.checked['project'])
    def reject(self, change):
        change(self.project)
        with self.assertRaises(ValueError):
            m.validate_project(self.project)
    def test_pending_source_and_exact_sixteen_original_assets(self):
        self.assertEqual(207, self.project['generation'])
        self.assertIsNone(self.checked['manifest']['generated_bank_sha256'])
        self.assertFalse(self.checked['manifest']['runtime_verified'])
        self.assertEqual(12288704, sum(a['bytes'] for a in self.checked['selected']))
        self.assertEqual(list(m.SELECTED), [s['id'] for s in self.project['sounds']])
        self.assertEqual(10, len(self.checked['script']['actions']))
        self.assertFalse(m.validate_script(self.checked['script'], self.checked['script_schema'])['runtime_executed'])
        self.assertEqual(['start'] + ['state'] * 8 + ['stop'], [a['operation'] for a in self.checked['script']['actions']])
        with self.assertRaises(ValueError):
            m.strict_json('{"schema":1,"schema":2}')
        altered = copy.deepcopy(self.checked['script'])
        altered['actions'][1]['unknown'] = True
        with self.assertRaises(ValueError):
            m.validate_script(altered, self.checked['script_schema'])
        for sound, asset in zip(self.project['sounds'], self.checked['selected']):
            self.assertEqual(asset['sha256'], sound['source_import']['source_hash'])
            self.assertEqual({'start':0, 'end':384000}, sound['source_import']['loop'])
    def test_four_fixed_states_and_four_required_streams_each(self):
        self.assertEqual(['explore','tension','combat','dialogue'], [s['id'] for s in self.project['states']])
        self.assertEqual([4,4,4,4], [s['layers']['count'] for s in self.project['segments']])
        self.assertTrue(all(s['storage'] == 'streaming' for s in self.project['segments']))
        self.assertTrue(all(l['required'] for l in self.project['layers']))
        self.assertEqual(['fixed'] * 4, [s['kind'] for s in self.project['selectors']])
        self.assertEqual(16, len(set(l['sound'] for l in self.project['layers'])))
        self.reject(lambda p: p['segments'][0].update(storage='resident'))
    def test_unreferenced_zero_step_schema_sentinel(self):
        for table in ('fills','transitions','transition_paths'):
            self.project = copy.deepcopy(self.checked['project'])
            self.reject(lambda p: p.pop(table))
        p = self.checked['project']
        self.assertEqual({'first':0, 'count':0}, p['fills'][0]['steps'])
        self.assertEqual('dialogue-exit', p['fills'][0]['source_exit'])
        self.assertEqual('explore-entry', p['fills'][0]['target_entry'])
        self.assertNotIn('fill_steps', p)
        self.assertTrue(all('fill' not in x for x in p['transitions'] + p['transition_paths']))
    def test_all_four_tails_are_125ms_at_original_authored_dwell(self):
        p = self.project
        for transition in p['transitions']:
            self.assertEqual(6000, transition['fade_ticks'] * 48000 * 60 // (120 * 960))
            self.assertEqual(6000, transition['overlap_frames'])
            self.assertEqual('authored_exit_cue', transition['sync'])
            self.assertEqual('reject', transition['fallback'])
        self.assertEqual([0,3840] * 4, [c['tick'] for c in p['cues']])
        self.assertEqual([6000] * 4, [c['tail_frames'] for c in p['cues'][1::2]])
        self.assertTrue(all(96000 + 6000 < s['loop_end'] for s in p['segments']))
        self.reject(lambda p: p['transitions'][3].update(fade_ticks=960, overlap_frames=24000))
    def test_explicit_single_path_cycle_no_condition_or_extra_composition(self):
        p = self.project
        expected = [('explore','tension'),('tension','combat'),('combat','dialogue'),('dialogue','explore')]
        self.assertEqual(expected, [(t['from'],t['to']) for t in p['transitions']])
        self.assertEqual(list(range(4)), [t['authored_order'] for t in p['transitions']])
        self.assertEqual([{'first':i,'count':1} for i in range(4)], [t['paths'] for t in p['transitions']])
        self.assertTrue(all(x['handoff'] == 'continuous' for x in p['transition_paths']))
        self.assertTrue(all('condition' not in x for x in p['transitions'] + p['candidates']))
        for name in ('contexts','parameters','logic','instructions','sidechains','acoustic_profiles'):
            self.assertNotIn(name, p)
        for change in (lambda p: p['transitions'][3].update(to='tension'),
                       lambda p: p['transitions'][0].update(condition='fake-bool'),
                       lambda p: p['transition_paths'][0].update(handoff='hard_cut'),
                       lambda p: p['layers'][0].update(required=False)):
            self.project = copy.deepcopy(self.checked['project']); self.reject(change)
    def test_typed_platform_index_and_hash_are_source_only(self):
        self.assertEqual('561c61a84b6db69479bf679cad9cdba7e3b11d29f05095219c5be233ec02b321', m.typed_platform_hash(self.project))
        self.assertEqual(m.base.PLATFORM_FIELDS, {k:v for k,v in self.project['platforms'][0].items() if k not in ('id','profile_hash')})
        self.assertFalse(m.validate_project(self.project)['compiler_executed'])
        self.reject(lambda p: p['platforms'][0].update(resident_limit_bytes=8388608))
    def test_reference_closure_and_exact_import_hashes(self):
        for change in (lambda p: p['sounds'][0]['source_import'].update(source_hash='0' * 64),
                       lambda p: p['candidates'][3].update(segment='explore-loop'),
                       lambda p: p['transition_paths'][0].update(target_entry='explore-entry'),
                       lambda p: p['layers'][12].update(sound='explore-harmony')):
            self.project = copy.deepcopy(self.checked['project']); self.reject(change)
    def test_empty_markers_and_nofollow_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with m.direct.directory(root) as fd: m.create_directories(fd)
            m.verify_directories(root)
            (root / 'markers' / 'unexpected').write_bytes(b'x')
            with self.assertRaises(ValueError): m.verify_directories(root)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp); (root / 'audio').mkdir(); (root / 'actual').mkdir()
            os.symlink('actual', root / 'markers')
            with self.assertRaises(OSError): m.verify_directories(root)

if __name__ == '__main__': unittest.main()
