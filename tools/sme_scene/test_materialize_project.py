"""Pure source preparation tests; no author compiler, runtime or audio generator."""
import importlib.util
import json
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest import mock

spec=importlib.util.spec_from_file_location('scene_project_materializer',Path(__file__).with_name('materialize_project.py'))
m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)


class MaterializeProjectTests(unittest.TestCase):
    def sources(self): return m.TEMPLATE.read_bytes(),m.SCRIPT.read_bytes()
    def variant(self,name): return m.transform(*self.sources(),name)

    def test_frozen_template_identity(self):
        a,b=self.sources();self.assertEqual(m.sha(a),m.TEMPLATE_SHA);self.assertEqual(m.sha(b),m.SCRIPT_SHA)

    def test_compatibility_real_project_unchanged(self):
        project,script,spec,sources=self.variant('compatibility')
        self.assertEqual(project,self.sources()[0]);self.assertEqual(len(sources),16)
        self.assertEqual(json.loads(spec)['scenes'][0],{'label':'explore','state':'explore'})
        self.assertEqual(len(json.loads(script)['actions']),10)

    def test_harbor_actual_entity_names_distinct(self):
        original=tomllib.loads(self.sources()[0].decode());project=tomllib.loads(self.variant('harbor')[0].decode())
        for key in ('states','transitions','segments','sounds','layers','selectors','candidates','cues','transition_paths'):
            self.assertFalse({x['id'] for x in original[key]} & {x['id'] for x in project[key]})
        self.assertNotEqual(original['generation'],project['generation'])
        self.assertEqual(original['platforms'],project['platforms']);self.assertEqual(original['profile'],project['profile'])

    def test_harbor_actual_audio_group_rebinding(self):
        original=tomllib.loads(self.sources()[0].decode());project,_,_,sources=self.variant('harbor');new=tomllib.loads(project.decode())
        self.assertEqual(sources[4]['original_path'],'audio/dialogue-harmony.wav')
        self.assertEqual(new['sounds'][4]['source_import']['source_hash'],original['sounds'][12]['source_import']['source_hash'])
        self.assertEqual(sorted(x['sha256'] for x in sources),sorted(s['source_import']['source_hash'] for s in original['sounds']))

    def test_transition_order_and_initial_state_preserved(self):
        for variant in m.VARIANTS:
            raw,_,spec,_=self.variant(variant);project=tomllib.loads(raw.decode());spec=json.loads(spec)
            self.assertEqual(project['initial_state'],spec['scenes'][0]['state'])
            for i,edge in enumerate(project['transitions']):
                self.assertEqual(edge['id'],spec['transitions'][i]);self.assertEqual(edge['from'],spec['scenes'][i]['state'])
                self.assertEqual(edge['to'],spec['scenes'][(i+1)%4]['state']);self.assertEqual(edge['overlap_frames'],6000)

    def test_script_same_times_real_labels(self):
        original=json.loads(self.sources()[1]);_,raw,spec,_=self.variant('harbor');script=json.loads(raw);spec=json.loads(spec)
        for old,new in zip(original['actions'],script['actions']):
            for key in ('action_id','at_frame','deadline_frame','operation','expected'):self.assertEqual(old[key],new[key])
        self.assertEqual(script['actions'][8]['scene'],spec['scenes'][0]['label']);self.assertIsNone(script['actions'][9]['scene'])

    def test_exact_input_and_single_stage_budget(self):
        for variant in m.VARIANTS:
            project,script,spec,sources=self.variant(variant)
            self.assertEqual(sum(s['bytes'] for s in sources),12288704)
            self.assertLess(sum(s['bytes'] for s in sources)+len(project)+len(script)+len(spec)+128*1024,m.CAP)
            self.assertEqual(len({s['path'] for s in sources}),16)

    def test_unknown_variant_and_wrong_shape(self):
        with self.assertRaises(ValueError):self.variant('unknown')
        with self.assertRaises(ValueError):json.loads('{"audio_bytes":1,"audio_bytes":2}',object_pairs_hook=m.reject_duplicates)
        raw,script=self.sources()
        with self.assertRaises(ValueError):m.transform(b'schema="bad"',script,'harbor')

    def test_regular_file_size_and_directory_rejection(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);path=root/'file';path.write_bytes(b'1234')
            self.assertEqual(m.read(path,4),b'1234')
            with self.assertRaises(ValueError):m.read(path,3)
            with self.assertRaises(ValueError):m.read(root,10)

    def test_symlink_components_and_file_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);(root/'real').mkdir();(root/'real'/'file').write_bytes(b'x')
            (root/'link').symlink_to(root/'real',target_is_directory=True);(root/'file-link').symlink_to(root/'real'/'file')
            for path in (root/'link'/'file',root/'file-link'):
                with self.assertRaises(OSError):m.read(path,10)

    def test_existing_output_protected_before_reads(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp);source=root/'source';source.mkdir();out=root/'out';out.mkdir();(out/'owned').write_bytes(b'keep')
            with mock.patch.object(m,'read',side_effect=AssertionError('must not read')):
                with self.assertRaises(ValueError):m.prepare(source,'compatibility',out)
            self.assertEqual((out/'owned').read_bytes(),b'keep')

    def test_nested_output_protected_before_reads(self):
        with tempfile.TemporaryDirectory() as temp:
            root=Path(temp)
            with mock.patch.object(m,'read',side_effect=AssertionError('must not read')):
                with self.assertRaises(ValueError):m.prepare(root,'compatibility',root/'new')


if __name__=='__main__':unittest.main()
