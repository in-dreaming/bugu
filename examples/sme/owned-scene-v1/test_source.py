#!/usr/bin/env python3
"""Combat source/copy tests only; never generator/compiler/codec/runtime."""
import copy
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import materialize as m

# Reuse ONLY the audited fixture-domain function. Loading its module defines
# old TestCase classes there, but none are imported into this module/discovery.
# verify_source pins the exact file before load. No unittest.main in that load.
checked_source = m.verify_source()
old_test_path = m.REPOSITORY / m.BASE_RELATIVE / 'test_source.py'
spec = importlib.util.spec_from_file_location('lantern_scene_audited_tests', old_test_path)
audited_tests = importlib.util.module_from_spec(spec)
previous = sys.modules.get('materialize')
bytecode = sys.dont_write_bytecode
try:
    sys.modules['materialize'] = m.base
    sys.dont_write_bytecode = True
    spec.loader.exec_module(audited_tests)
finally:
    sys.dont_write_bytecode = bytecode
    if previous is None: sys.modules.pop('materialize', None)
    else: sys.modules['materialize'] = previous


def scene_domain(project, checked):
    # Bijection only; never normalize an incorrect hash/capability/range away.
    m.require(project['generation'] == 202, 'combat generation')
    selected = {a['logical_id']: a for a in checked['selected']}
    for sound in project['sounds']:
        m.require(sound['id'] in selected and sound['source_import']['source_hash'] == selected[sound['id']]['sha256'], 'combat source identity/hash')
    normalized = m.rename_scene(project, 'combat', 'explore')
    normalized['generation'] = 201
    originals = {s['id']: s for s in checked['stream_project']['sounds']}
    for sound in normalized['sounds']:
        m.require(sound['id'] in originals, 'combat rename identity')
        sound['source_import']['source_hash'] = originals[sound['id']]['source_import']['source_hash']
    pending = audited_tests.fixture_domain(normalized)
    m.validate_project(project, checked['stream_project'], checked['selected'])
    return pending


class SceneTests(unittest.TestCase):
    def setUp(self):
        self.checked = m.verify_source()
        self.project = copy.deepcopy(self.checked['project'])

    def reject(self, mutate, reason):
        mutate(self.project)
        with self.assertRaisesRegex(ValueError, reason): scene_domain(self.project, self.checked)

    def test_valid_source_and_pending_not_generated(self):
        pending = scene_domain(self.project, self.checked)
        self.assertTrue({'chunks', 'seeks', 'codecs', 'blob'} <= pending)
        self.assertIsNone(self.checked['manifest']['generated_bank_sha256'])
        self.assertFalse(self.checked['manifest']['runtime_verified'])
        self.assertEqual(3072176, sum(a['bytes'] for a in self.checked['selected']))

    def test_bijective_name_order_and_typed_platform(self):
        order = ('sounds','states','themes','segments','selectors','layers','tempos','cues','buses')
        names = [r['id'] for t in order for r in self.project[t]]
        self.assertEqual(16, len(names)); self.assertEqual(16, len(set(names)))
        self.assertNotIn(m.base.PROFILE_ID, names)
        self.assertEqual(self.checked['stream_project']['platforms'], self.project['platforms'])
        self.assertEqual('910d13ebf82ac075479f619e006b4a4c9497892db283e3bb2c04130bfc369caf', m.base.platform_hash())
        self.assertEqual(self.project, m.rename_scene(m.rename_scene(self.project, 'combat', 'explore'), 'explore', 'combat'))

    def test_unused_transitions_and_missing_stream_capability(self):
        self.reject(lambda p:p['required_capabilities'].append('transitions'), '^missing required tables: fills,transitions$')
        self.project = copy.deepcopy(self.checked['project'])
        self.reject(lambda p:p['required_capabilities'].remove('streaming'), 'storage capability')

    def test_wrong_combat_hash_and_generation_rejected(self):
        self.reject(lambda p:p['sounds'][0]['source_import'].update(source_hash='0'*64), 'combat source identity/hash')
        self.project = copy.deepcopy(self.checked['project'])
        self.reject(lambda p:p.update(generation=201), 'combat generation')

    def test_refs_ranges_required_and_layout_rejected(self):
        mutations = [(lambda p:p['layers'][0].update(sound='absent'), 'reference:'),
                     (lambda p:p['segments'][0]['layers'].update(count=5), 'range:'),
                     (lambda p:p['layers'][0].update(required=False), 'required layer bool'),
                     (lambda p:p['sounds'][0].update(layout='stereo'), 'sound layout'),
                     (lambda p:p['tempo_spans'][0].update(end_tick=1), 'tempo duration')]
        for mutate, reason in mutations:
            self.project = copy.deepcopy(self.checked['project'])
            with self.subTest(reason=reason): self.reject(mutate, reason)

    def test_exact_reduction_rejects_extra_and_nonbijection(self):
        self.reject(lambda p:p['states'][0].update(minimum_hold_bars=1), 'exact audited streaming reduction')
        self.project = copy.deepcopy(self.checked['project'])
        self.reject(lambda p:p['layers'][0].update(id='combat-bass-layer'), 'fixture ids: layers')

    def test_mocked_success_layout_and_bytes(self):
        # Invalid placeholder bytes test copying only; validation mocked explicitly.
        audio = {'audio/'+a['logical_id']+'.wav':b'\0'*a['bytes'] for a in self.checked['selected']}
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)/'fresh'
            with mock.patch.object(m.direct,'read_audio',return_value=audio), mock.patch.object(m.base,'verify_wav') as verify:
                receipt=m.materialize(Path(d)/'unused',out)
            self.assertEqual(4,verify.call_count);m.verify_directories(out)
            files=[f for f in out.rglob('*') if f.is_file()]
            self.assertEqual(9,len(files));self.assertEqual(4,sum(f.suffix=='.wav' for f in files))
            self.assertEqual(3072176,sum(f.stat().st_size for f in files if f.suffix=='.wav'))
            self.assertEqual(receipt['staged_bytes'],sum(f.stat().st_size for f in files))
            self.assertLessEqual(receipt['staged_bytes'],4*1024*1024)
            self.assertEqual([],list((out/'markers').iterdir()))
            with mock.patch.object(m.direct,'read_audio',return_value=audio), mock.patch.object(m.base,'verify_wav'):
                with self.assertRaises(FileExistsError):m.materialize(Path(d)/'unused',out)

    def test_directory_contract_rejects_missing_symlink_and_file(self):
        for kind in ('missing','symlink','file'):
            with self.subTest(kind=kind),tempfile.TemporaryDirectory() as d:
                root=Path(d);(root/'audio').mkdir()
                if kind=='symlink':(root/'markers').symlink_to('audio',target_is_directory=True)
                if kind=='file':(root/'markers').write_bytes(b'not-directory')
                with self.assertRaises(OSError):m.verify_directories(root)

    def test_nonempty_markers_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            with m.direct.directory(d) as fd:m.create_directories(fd)
            (Path(d)/'markers/unexpected').write_bytes(b'fixture')
            with self.assertRaisesRegex(ValueError,'markers must be empty'):m.verify_directories(d)

    def test_audio_failure_creates_no_output(self):
        with tempfile.TemporaryDirectory() as d:
            out=Path(d)/'fresh'
            with mock.patch.object(m.direct,'read_audio',side_effect=ValueError('bad original audio')):
                with self.assertRaises(ValueError):m.materialize(Path(d)/'unused',out)
            self.assertFalse(out.exists())

if __name__ == '__main__':
    unittest.main()
