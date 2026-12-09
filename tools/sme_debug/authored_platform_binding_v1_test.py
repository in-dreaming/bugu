"""Read-only golden checks of the fixture mirror; never a native-parse proof.
No fixture writes, native commands, compilation, or runtime are performed.
"""
import pathlib
import re
import hashlib
import unittest
from authored_timing_fixtures_v1 import platform_binding, schema_struct_body

BASE=pathlib.Path(__file__).resolve().parents[3]
OLD='561c61a84b6db69479bf679cad9cdba7e3b11d29f05095219c5be233ec02b321'
NEW='59f2eeaa230516e4cf3a0e7c967c234d9644bf750e4565ef3c7cc6a1f4719a88'

# Qualification-evidence helper, not a standalone checkout product unit test.
INPUT_PINS = {'web-stinger-media-e2e-20cabb7/fixtures-01/prepared-128/project.toml': '3e2fadc7614531cc46e8e7710fa098478ce9c91d9ee9d2769f3743f993fc80b1', 'evidence/authored-timing-producer-diagnostic02/bound-project.toml': 'b05159c4bed38a8f8cc64c967e07ba40bb9d5473ad10e888ca7eca290c9b5a14', 'authored-timing-fixtures-01/A-bypass/raw/project.toml': '06418dbddfd9d5629b861264deddb61703fe042306987305addb939597cfb54a', 'authored-timing-fixtures-01/A-enabled/raw/project.toml': 'eb2ef6c668cf9d2d835c2b1b1abf63625a969bd39594fca497c8e42b5ac862bc', 'authored-timing-fixtures-01/B-bypass/raw/project.toml': 'addeb88d6dc74687ff55261bbcf11a83008a7238c4877ccf1c7bb0866fca76e3', 'authored-timing-fixtures-01/B-enabled/raw/project.toml': '722fb55ca7d15525427e8874776bd50b1cd2603ba5b0037253ec425de26311b2'}

class PlatformBindingGoldenTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for relative,expected in INPUT_PINS.items():
            path=BASE/relative
            if path.is_symlink() or hashlib.sha256(path.read_bytes()).hexdigest()!=expected:
                raise ValueError('golden evidence identity changed: '+relative)
    def test_single_and_multiline_named_boundaries(self):
        schema=(BASE/'source/src/assets/music_schema.zig').read_text()
        for name,named in [('State',True),('Selector',True),('Cue',True),('Bus',True),('Candidate',False),('TempoSpan',False)]:
            with self.subTest(record=name):
                body=schema_struct_body(schema,name)
                self.assertIsNotNone(body)
                self.assertEqual(re.search(r'\bkey: Named\s*=',body) is not None,named)
                self.assertNotIn('pub const',body)
    def test_original_creator_template(self):
        p=BASE/'web-stinger-media-e2e-20cabb7/fixtures-01/prepared-128/project.toml'
        result=platform_binding(p.read_bytes())
        self.assertEqual(result['key_name'],60)
        self.assertEqual(result['declared_hash'],OLD)
        self.assertEqual(result['computed_hash'],OLD)
    def test_preserved_failed_native_bound_source(self):
        p=BASE/'evidence/authored-timing-producer-diagnostic02/bound-project.toml'
        result=platform_binding(p.read_bytes())
        self.assertEqual(result['key_name'],61)
        self.assertEqual(result['declared_hash'],OLD)
        self.assertEqual(result['computed_hash'],NEW)
    def test_four_preserved_generated_sources(self):
        for name in ['A-bypass','A-enabled','B-bypass','B-enabled']:
            with self.subTest(case=name):
                result=platform_binding((BASE/'authored-timing-fixtures-01'/name/'raw/project.toml').read_bytes())
                self.assertEqual(result['key_name'],61)
                self.assertEqual(result['declared_hash'],OLD)
                self.assertEqual(result['computed_hash'],NEW)

if __name__=='__main__':unittest.main()
