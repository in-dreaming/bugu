#!/usr/bin/env python3
"""Fixture-source tests only: no generation, compiler, codec or runtime calls."""
import copy
import os
from pathlib import Path
import tempfile
import unittest
import materialize as m


class SelectorSourceTests(unittest.TestCase):
    def setUp(self):
        self.checked = m.verify_source()
        self.project = copy.deepcopy(self.checked['project'])

    def reject(self, mutate):
        mutate(self.project)
        with self.assertRaisesRegex(ValueError, 'exact resident selector fixture graph'):
            m.validate_project(self.project)

    def test_source_identity_is_pending(self):
        self.assertEqual(204, self.project['generation'])
        self.assertIsNone(self.checked['manifest']['generated_bank_sha256'])
        self.assertFalse(self.checked['manifest']['runtime_verified'])
        self.assertEqual(3072176, sum(a['bytes'] for a in self.checked['selected']))
        self.assertEqual(6144000, m.DECODED_BYTES)
        self.assertFalse(m.validate_project(self.project)['compiler_executed'])

    def test_required_logic_transition_tables_and_unused_sentinel(self):
        for table in ('parameters','contexts','logic','instructions','transitions','transition_paths','fills'):
            with self.subTest(table=table):
                self.project = copy.deepcopy(self.checked['project'])
                self.reject(lambda p:p.pop(table))
        p = self.checked['project']
        self.assertEqual({'first':0,'count':0}, p['fills'][0]['steps'])
        self.assertTrue(all('fill' not in row for row in p['transitions'] + p['transition_paths']))
        self.assertNotIn('fill_steps', p)

    def test_exact_selector_logic_references_and_branches(self):
        mutations = [lambda p:p['contexts'][0].update(kind='integer'),
                     lambda p:p['instructions'][0].update(reference='absent'),
                     lambda p:p['instructions'][3].update(op='return_bool'),
                     lambda p:p['candidates'][1].update(condition='melodic-false'),
                     lambda p:p['selectors'][1]['candidates'].update(count=1),
                     lambda p:p['transition_paths'][1].update(target_entry='combat-harmony-entry')]
        for mutate in mutations:
            self.project = copy.deepcopy(self.checked['project'])
            self.reject(mutate)

    def test_hard_cut_only_no_fill_fade_overlap(self):
        for mutate in (lambda p:p['transition_paths'][0].update(handoff='continuous'),
                       lambda p:p['transitions'][0].update(overlap_frames=256),
                       lambda p:p['transitions'][0].update(fade_ticks=1),
                       lambda p:p['transitions'][0].update(fill='selector-unused-zero-step')):
            self.project = copy.deepcopy(self.checked['project'])
            self.reject(mutate)

    def test_actual_full_music_sources_not_cropped_or_streamed(self):
        p = self.project
        self.assertEqual(list(m.SELECTED), [s['id'] for s in p['sounds']])
        for sound, asset in zip(p['sounds'], self.checked['selected']):
            self.assertEqual(asset['sha256'], sound['source_import']['source_hash'])
            self.assertEqual({'start':0,'end':384000}, sound['source_import']['loop'])
        self.assertEqual([2,1,1], [s['layers']['count'] for s in p['segments']])
        self.assertTrue(all(s['storage'] == 'resident' for s in p['segments']))
        self.reject(lambda p:p['sounds'][0]['source_import'].update(source_hash='0'*64))

    def test_typed_profile_and_named_index_not_a_bank_hash(self):
        self.assertEqual('e820f315313b59a75f60620aa8d78237d60a01e44d6444f14b5fe71ca278b4d1', m.typed_platform_hash(self.project))
        self.assertEqual(m.base.PLATFORM_FIELDS, {k:v for k,v in self.project['platforms'][0].items() if k not in ('id','profile_hash')})
        self.assertLess(m.DECODED_BYTES, self.project['platforms'][0]['max_blob_bytes'])
        self.reject(lambda p:p['platforms'][0].update(profile_hash='0'*64))

    def test_first_bar_exit_and_real_target_entries(self):
        self.assertEqual([0,3840,0,0], [c['tick'] for c in self.project['cues']])
        self.assertEqual('next_bar', self.project['transitions'][0]['sync'])
        self.assertEqual({'first':0,'count':2}, self.project['transitions'][0]['paths'])
        self.reject(lambda p:p['cues'][1].update(tick=15360))

    def test_required_layout_empty_markers_and_nofollow(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            with m.direct.directory(root) as fd: m.create_directories(fd)
            m.verify_directories(root)
            (root/'markers'/'unexpected').write_bytes(b'x')
            with self.assertRaisesRegex(ValueError, 'markers must be empty'): m.verify_directories(root)
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root/'audio').mkdir(); (root/'actual').mkdir()
            os.symlink('actual', root/'markers')
            with self.assertRaises(OSError): m.verify_directories(root)


if __name__ == '__main__':
    unittest.main()
