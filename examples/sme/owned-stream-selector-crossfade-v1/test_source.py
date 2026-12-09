"""Exact reduced source contract; never claims to replace real compiler admission."""
import copy
import os
from pathlib import Path
import tempfile
import unittest
import materialize as m

class SourceTests(unittest.TestCase):
    def setUp(self):
        self.checked=m.verify_source()
        self.project=copy.deepcopy(self.checked['project'])
    def reject(self, change):
        change(self.project)
        with self.assertRaises(ValueError):m.validate_project(self.project)
    def test_pending_source_and_exact_original_assets(self):
        self.assertEqual(206,self.project['generation'])
        self.assertIsNone(self.checked['manifest']['generated_bank_sha256'])
        self.assertFalse(self.checked['manifest']['runtime_verified'])
        self.assertEqual(9216528,sum(a['bytes'] for a in self.checked['selected']))
        self.assertEqual(list(m.SELECTED),[s['id'] for s in self.project['sounds']])
        for s,a in zip(self.project['sounds'],self.checked['selected']):
            self.assertEqual(a['sha256'],s['source_import']['source_hash'])
            self.assertEqual({'start':0,'end':384000},s['source_import']['loop'])
    def test_fixed_source_and_conditional_targets_twelve_streams(self):
        self.assertEqual([4,4,4],[s['layers']['count'] for s in self.project['segments']])
        self.assertTrue(all(s['storage']=='streaming' for s in self.project['segments']))
        self.assertTrue(all(l['required'] for l in self.project['layers']))
        self.assertEqual(['fixed','condition'],[s['kind'] for s in self.project['selectors']])
        self.reject(lambda p:p['segments'][0].update(storage='resident'))
    def test_required_schema_sentinel_not_referenced(self):
        for table in ('fills','transitions','transition_paths'):
            self.project=copy.deepcopy(self.checked['project']);self.reject(lambda p:p.pop(table))
        p=self.checked['project']
        self.assertEqual({'first':0,'count':0},p['fills'][0]['steps'])
        self.assertEqual('combat-exit',p['fills'][0]['source_exit'])
        self.assertEqual('explore-entry',p['fills'][0]['target_entry'])
        self.assertNotIn('fill_steps',p)
        self.assertEqual(1,len(p['parameters']))
        self.assertIn('logic',p['required_capabilities'])
        self.assertTrue(all('fill' not in x for x in p['transitions']+p['transition_paths']))
    def test_direct_timing_and_release_high_bound(self):
        p=self.project;t=p['transitions'][0]
        self.assertEqual(6000,t['fade_ticks']*48000*60//(120*960))
        self.assertEqual(6000,t['overlap_frames']);self.assertLessEqual(6000,7168)
        self.assertEqual('authored_exit_cue',t['sync']);self.assertEqual('reject',t['fallback'])
        self.assertEqual([0,3840,0,3840,0,3840],[c['tick'] for c in p['cues']])
        self.assertEqual(6000,p['cues'][1]['tail_frames'])
        self.assertLess(96000+6000,p['segments'][0]['loop_end'])
        self.reject(lambda p:p['transitions'][0].update(fade_ticks=960,overlap_frames=24000))
    def test_two_conditioned_single_paths_no_broad_composition(self):
        self.assertEqual({'first':0,'count':1},self.project['transitions'][0]['paths'])
        self.assertEqual({'first':1,'count':1},self.project['transitions'][1]['paths'])
        self.assertEqual(['choice-false','choice-true'],[x['condition'] for x in self.project['transitions']])
        self.assertTrue(all(x['handoff']=='continuous' for x in self.project['transition_paths']))
        for change in (lambda p:p['transition_paths'][0].update(handoff='hard_cut'),
                       lambda p:p['transitions'][0].update(fill='crossfade-unused-zero-step'),
                       lambda p:p.update(contexts=[{'id':'injected'}]),
                       lambda p:p['layers'][0].update(required=False)):
            self.project=copy.deepcopy(self.checked['project']);self.reject(change)
    def test_typed_platform_index_and_hash_are_source_only(self):
        self.assertEqual('9c89a784ff28874096e135b79ee166b576802b6b58957cf6e389459f4b627fab',m.typed_platform_hash(self.project))
        self.assertEqual(m.base.PLATFORM_FIELDS,{k:v for k,v in self.project['platforms'][0].items() if k not in ('id','profile_hash')})
        self.assertFalse(m.validate_project(self.project)['compiler_executed'])
        self.reject(lambda p:p['platforms'][0].update(resident_limit_bytes=8388608))
    def test_reference_closure_and_exact_import_hashes(self):
        for change in (lambda p:p['sounds'][0]['source_import'].update(source_hash='0'*64),
                       lambda p:p['candidates'][1].update(segment='explore-loop'),
                       lambda p:p['transition_paths'][0].update(target_entry='explore-entry'),
                       lambda p:p['layers'][4].update(sound='explore-harmony')):
            self.project=copy.deepcopy(self.checked['project']);self.reject(change)
    def test_empty_markers_and_nofollow_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            with m.direct.directory(root) as fd:m.create_directories(fd)
            m.verify_directories(root)
            (root/'markers'/'unexpected').write_bytes(b'x')
            with self.assertRaises(ValueError):m.verify_directories(root)
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);(root/'audio').mkdir();(root/'actual').mkdir();os.symlink('actual',root/'markers')
            with self.assertRaises(OSError):m.verify_directories(root)

if __name__=='__main__':unittest.main()
