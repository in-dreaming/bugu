#!/usr/bin/env python3
"""Source-only contract tests; no generator, Zig, codec, CLI or runtime calls."""
import copy
import hashlib
import re
import struct
import json
import os
from pathlib import Path
import tempfile
import tomllib
import unittest
from unittest import mock
import materialize as m

# Test-only projection of REVIEW-domain-contract.md. This is deliberately limited
# to the four-stem fixture, not a compiler or a claim that derived IR exists.
TABLE_CAPABILITIES = {
    **dict.fromkeys(('strings', 'sounds', 'states', 'themes', 'segments', 'layers', 'platforms',
                     'codecs', 'import_policies', 'import_reports', 'quality_reports', 'string_data', 'blob', 'remaps'), 'core'),
    **dict.fromkeys(('selectors', 'candidates'), 'selection'),
    **dict.fromkeys(('transitions', 'fills', 'fill_steps', 'transition_paths'), 'transitions'),
    **dict.fromkeys(('tempos', 'cues', 'tempo_spans', 'beats', 'bars', 'anchors', 'beat_groups',
                     'tempo_meters', 'tempo_queries', 'tempo_tick_frames'), 'tempo'),
    **dict.fromkeys(('parameters', 'contexts', 'logic', 'instructions'), 'logic'),
    **dict.fromkeys(('curves', 'curve_points'), 'curves'),
    **dict.fromkeys(('buses', 'bus_sends'), 'bus'),
    **dict.fromkeys(('chunks', 'seeks'), 'streaming'),
    'stingers': 'stingers', 'sidechains': 'sidechain', 'acoustic_profiles': 'acoustic',
    **dict.fromkeys(('graph_configs', 'graph_nodes', 'graph_edges', 'graph_matrices', 'graph_effects',
                     'graph_presets', 'graph_targets'), 'bus_graph'),
    **dict.fromkeys(('policy_configs', 'stinger_policies', 'acoustic_policy_profiles',
                     'acoustic_policy_inputs', 'automation_duck_presets'), 'music_policy_v1'),
}
MANDATORY = set(('strings sounds states parameters contexts themes segments selectors layers transitions '
                 'tempos cues fills stingers logic curves buses sidechains acoustic_profiles platforms codecs '
                 'chunks seeks import_policies import_reports quality_reports string_data blob policy_configs').split())
AUTHORED_COUNTS = dict(sounds=4, states=1, themes=1, segments=1, selectors=1, layers=4,
                       tempos=1, cues=2, buses=1, platforms=1, candidates=1, tempo_spans=1)
ROOT_FIELDS = {'schema', 'generation', 'initial_state', 'profile', 'required_capabilities'}


def domain_require(condition, message):
    if not condition:
        raise ValueError(message)


def fixture_domain(project):
    """Return *pending* producer obligations after source-level checks only."""
    caps = project.get('required_capabilities', [])
    domain_require(type(caps) is list and all(type(c) is str for c in caps), 'capability types')
    domain_require(len(caps) == len(set(caps)) and set(caps) <= set(TABLE_CAPABILITIES.values()) | {'multichannel'}, 'capability names')
    caps = set(caps)
    for table, capability in TABLE_CAPABILITIES.items():
        if project.get(table):
            domain_require(capability in caps, 'undeclared capability: ' + table)
    # These are future duties, never manufactured IR/counts. Conditional source
    # predicates prevent treating a missing media input as producer coverage.
    pending = set()
    if any(project.get(t) for t in ('sounds', 'states', 'themes', 'segments', 'platforms')):
        pending.update(('strings', 'string_data'))
    sounds = project.get('sounds', [])
    if sounds and all(type(s.get('source')) is str and s['source'].startswith('audio/') and
                      type(s.get('source_import')) is dict for s in sounds):
        pending.update(('codecs', 'import_policies', 'import_reports', 'quality_reports', 'blob'))
        if 'streaming' in caps and any(s.get('storage') == 'streaming' for s in project.get('segments', [])):
            pending.update(('chunks', 'seeks'))
    missing = {t for t in MANDATORY if TABLE_CAPABILITIES[t] in caps and not project.get(t) and t not in pending}
    domain_require(not missing, 'missing required tables: ' + ','.join(sorted(missing)))
    domain_require('core' in caps, 'core required')
    domain_require(set(project) == ROOT_FIELDS | set(AUTHORED_COUNTS), 'fixture table/root allowlist')
    for table, count in AUTHORED_COUNTS.items():
        rows = project[table]
        domain_require(type(rows) is list and len(rows) == count, 'fixture count: ' + table)
        ids = [row.get('id') for row in rows]
        domain_require(all(type(i) is str and i and '\0' not in i for i in ids) and len(set(ids)) == count, 'fixture ids: ' + table)
    def integer(value, bits=64):
        domain_require(type(value) is int and 0 <= value < (1 << bits), 'integer type/range')
        return value
    def reference(value, table):
        domain_require(type(value) is str and value in {r['id'] for r in project[table]}, 'reference: ' + table)
    def span(value, table, count):
        domain_require(type(value) is dict and set(value) == {'first', 'count'}, 'range shape')
        first, length = integer(value['first'], 32), integer(value['count'], 32)
        domain_require(first + length <= len(project[table]) and first == 0 and length == count, 'range: ' + table)
    reference(project['initial_state'], 'states'); reference(project['profile'], 'platforms')
    domain_require(project['schema'] == 'bugu.music.source/v1' and integer(project['generation']) in (200, 201), 'metadata')
    for table, field, target in (('states', 'theme', 'themes'), ('states', 'selector', 'selectors'),
            ('themes', 'initial_segment', 'segments'), ('segments', 'theme', 'themes'), ('segments', 'tempo', 'tempos'),
            ('candidates', 'segment', 'segments'), ('layers', 'segment', 'segments'), ('layers', 'sound', 'sounds'),
            ('layers', 'bus', 'buses'), ('cues', 'segment', 'segments')):
        for row in project[table]: reference(row[field], target)
    segment, tempo, tempo_span = project['segments'][0], project['tempos'][0], project['tempo_spans'][0]
    span(segment['layers'], 'layers', 4); span(segment['cues'], 'cues', 2)
    span(project['selectors'][0]['candidates'], 'candidates', 1); span(tempo['spans'], 'tempo_spans', 1)
    storage = segment['storage']
    domain_require(storage in ('resident', 'streaming') and ('streaming' in caps) == (storage == 'streaming'), 'storage capability')
    domain_require(project['generation'] == (201 if storage == 'streaming' else 200), 'generation storage')
    domain_require(integer(segment['loop_start']) == 0 and integer(segment['loop_end']) == 384000, 'segment loop')
    domain_require(type(tempo['loop_present']) is bool and tempo['loop_present'], 'tempo loop bool')
    ppq = integer(tempo['ppq'], 16); ticks = integer(tempo_span['end_tick'])
    bpm = integer(tempo_span['start_milli_bpm'], 32)
    domain_require(ppq == 960 and bpm == 120000 and integer(tempo_span['end_milli_bpm'], 32) == bpm and
                   integer(tempo_span['numerator'], 8) == integer(tempo_span['denominator'], 8) == 4, 'tempo shape')
    domain_require(ticks == 15360 and ticks * 48000 * 60000 == 384000 * bpm * ppq, 'tempo duration')
    domain_require(integer(tempo['loop_start_tick']) == 0 and integer(tempo['loop_end_tick']) == ticks, 'tempo loop')
    domain_require(project['selectors'][0]['kind'] == 'fixed', 'selector kind')
    domain_require([(r['kind'], integer(r['tick'])) for r in project['cues']] == [('entry', 0), ('exit', ticks)], 'cue shape')
    domain_require(len({r['sound'] for r in project['layers']}) == 4, 'distinct four sounds')
    for layer in project['layers']:
        domain_require(type(layer['required']) is bool and layer['required'], 'required layer bool')
        domain_require(type(layer['gain_db']) in (int, float) and layer['gain_db'] == 0, 'unity finite gain')
        domain_require(integer(layer.get('source_start', 0)) == 0, 'source start')
        domain_require('gain_curve' not in layer, 'no gain curve')
    for sound in sounds:
        domain_require(sound['layout'] == 'mono' and integer(sound['channels'], 16) == 1 and integer(sound['channel_mask'], 32) == 4, 'sound layout')
        domain_require(sound['source'] == 'audio/' + sound['id'] + '.wav', 'sound source')
        imported = sound['source_import']
        domain_require(integer(imported['version'], 32) == 1 and integer(imported['source_rate_hz'], 32) == 48000 and
                       imported['source_layout'] == 'mono' and integer(imported['source_channel_mask'], 32) == 4, 'source import layout')
        domain_require(integer(imported['loop']['start']) == 0 and integer(imported['loop']['end']) == 384000, 'source import loop')
        original = next((r for r in m.verify_source()['selected'] if r['logical_id'] == sound['id']), None)
        domain_require(original is not None and imported['source_hash'] == original['sha256'], 'original source hash')
    bus = project['buses'][0]
    domain_require(bus['layout'] == 'mono' and integer(bus['channel_mask'], 32) == 4, 'bus layout')
    for table, forbidden in (('segments', ('fallback_segment', 'emergency', 'pickup_ticks')),
                             ('selectors', ('fallback_segment', 'history_capacity', 'no_repeat_window')),
                             ('candidates', ('condition',)), ('buses', ('parent', 'sends'))):
        domain_require(not any(key in row for row in project[table] for key in forbidden), 'optional default contract')
    profile = project['platforms'][0]
    for key, value in m.PLATFORM_FIELDS.items():
        domain_require(integer(profile[key]) == value, 'platform limits')
    domain_require(4 * 384000 * 4 <= profile['resident_limit_bytes'], 'decoded budget')
    domain_require(profile['id'] == m.PROFILE_ID and profile['profile_hash'] == m.platform_hash(), 'typed profile')
    # Exact identities/field allowlist remain the materializer's separate
    # original-source reduction check. This helper adds semantic rejection.
    return frozenset(pending)


class SourceTests(unittest.TestCase):
    def setUp(self):
        self.original = tomllib.loads((m.REPOSITORY / 'examples/sme/project.toml').read_text())
        self.plain = tomllib.loads((m.HERE / 'plain-project.toml').read_text())
        self.stream = tomllib.loads((m.HERE / 'stream-project.toml').read_text())

    def test_frozen_source_only_manifest(self):
        p = m.verify_source()
        self.assertEqual(5, len(p['selected']))
        self.assertLessEqual(p['source_bytes'], m.SOURCE_BUDGET)
        self.assertIsNone(p['manifest']['generated_banks'])
        self.assertFalse(p['manifest']['runtime_verified'])

    def test_exact_reduction_and_common_platform(self):
        m.validate_projects(self.original, self.plain, self.stream)
        self.assertEqual(self.plain['platforms'], self.stream['platforms'])
        self.assertEqual(m.PROFILE['profile_hash'], m.platform_hash())
        self.assertEqual('910d13ebf82ac075479f619e006b4a4c9497892db283e3bb2c04130bfc369caf', m.platform_hash())

    def reject(self, mutate, streamed=True):
        plain, stream = copy.deepcopy(self.plain), copy.deepcopy(self.stream)
        mutate(stream if streamed else plain)
        with self.assertRaises(ValueError):m.validate_projects(self.original, plain, stream)

    def test_extra_state_rejected(self):
        self.reject(lambda p:p['states'].append(copy.deepcopy(p['states'][0])))

    def test_optional_layer_rejected(self):
        self.reject(lambda p:p['layers'][0].update(required=False))

    def test_resident_stream_rejected(self):
        self.reject(lambda p:p['segments'][0].update(storage='resident'))

    def test_streaming_plain_rejected(self):
        self.reject(lambda p:p['segments'][0].update(storage='streaming'), False)

    def test_changed_profile_rejected(self):
        self.reject(lambda p:p['platforms'][0].update(profile_hash='0'*64))

    def test_missing_streaming_capability_rejected(self):
        self.reject(lambda p:p['required_capabilities'].remove('streaming'))

    def test_changed_original_asset_hash_rejected(self):
        self.reject(lambda p:p['sounds'][0]['source_import'].update(source_hash='0'*64))

    def test_source_traversal_rejected(self):
        self.reject(lambda p:p['sounds'][0].update(source='../outside.wav'))

    def test_extra_runtime_data_rejected(self):
        self.reject(lambda p:p.update(chunks=[{'id':'not-authored'}]))

    def test_only_fixed_original_five_assets_selected(self):
        inventory = tomllib.loads((m.REPOSITORY/'examples/sme/LICENSES/assets.toml').read_text())
        selected = [row for name in m.SELECTED for row in inventory['assets'] if row['logical_id']==name]
        self.assertEqual(5,len(selected))
        self.assertEqual(m.SELECTED_AUDIO_BYTES,sum(row['bytes'] for row in selected))
        self.assertEqual(48000,selected[-1]['frames'])
        self.assertEqual(96044,selected[-1]['bytes'])
        self.assertEqual(m.STAGED_AUDIO_BYTES,2*sum(row['bytes'] for row in selected[:4])+selected[-1]['bytes'])
        self.assertEqual('MIT',inventory['license'])

    def test_shared_reader_rejects_symlink_leaf(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);(p/'real').write_bytes(b'fixture');(p/'link').symlink_to('real')
            with self.assertRaises(OSError):m.direct.read_file(p/'link',32)

    def test_shared_reader_rejects_symlink_parent(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d);(p/'real').mkdir();(p/'real'/'file').write_bytes(b'fixture');(p/'link').symlink_to('real',target_is_directory=True)
            with self.assertRaises(OSError):m.direct.read_file(p/'link'/'file',32)

    def test_shared_reader_rejects_over_budget_and_missing(self):
        with tempfile.TemporaryDirectory() as d:
            p=Path(d)/'file';p.write_bytes(b'12345')
            with self.assertRaises(ValueError):m.direct.read_file(p,4)
            with self.assertRaises(FileNotFoundError):m.direct.read_file(Path(d)/'missing',4)

    def test_shared_output_is_exclusive(self):
        with tempfile.TemporaryDirectory() as d:
            with m.direct.directory(d) as fd:
                m.direct.write_at(fd,'file',b'first')
                with self.assertRaises(FileExistsError):m.direct.write_at(fd,'file',b'replacement')
            self.assertEqual(b'first',(Path(d)/'file').read_bytes())

    def test_invalid_wav_hash_rejected_before_parse(self):
        asset={'path':'synthetic-negative-fixture.wav','bytes':4,'sha256':'0'*64,'frames':48000}
        with self.assertRaises(ValueError):m.verify_wav(b'nope',asset)

    def test_audio_validation_failure_creates_no_output(self):
        with tempfile.TemporaryDirectory() as d:
            out=Path(d)/'fresh'
            with mock.patch.object(m,'verify_source',return_value={'foundation':{'assets':[]}}), mock.patch.object(m.direct,'read_audio',side_effect=ValueError('missing original audio')):
                with self.assertRaises(ValueError):m.materialize(Path(d)/'audio',out)
            self.assertFalse(out.exists())

    def test_mocked_materialize_creates_author_project_layout(self):
        # Deliberately invalid placeholder bytes: this tests copying/layout only,
        # never claims generated WAVs or bypasses checks in production code.
        checked = m.verify_source()
        audio = {'audio/' + a['logical_id'] + '.wav': b'\0' * a['bytes']
                 for a in checked['selected']}
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / 'fresh'
            with mock.patch.object(m, 'verify_source', return_value=checked), \
                 mock.patch.object(m.direct, 'read_audio', return_value=audio), \
                 mock.patch.object(m, 'verify_wav') as wav_check:
                receipt = m.materialize(Path(d) / 'unused-audio', out)
            self.assertEqual(5, wav_check.call_count)
            self.assertEqual(list(m.REQUIRED_DIRECTORIES), receipt['required_directories'])
            m.verify_required_directories(out)
            for mode in ('plain', 'stream'):
                self.assertTrue((out / mode / 'project.toml').is_file())
                self.assertEqual([], list((out / mode / 'markers').iterdir()))
                self.assertEqual(4, len(list((out / mode / 'audio').iterdir())))
            files = [path for path in out.rglob('*') if path.is_file()]
            self.assertEqual(15, len(files))
            self.assertEqual(9, sum(path.suffix == '.wav' for path in files))
            self.assertEqual(6240396, sum(path.stat().st_size for path in files if path.suffix == '.wav'))
            self.assertEqual(receipt['staged_bytes'], sum(path.stat().st_size for path in files))
            self.assertLessEqual(receipt['staged_bytes'], m.STAGED_BUDGET)

    def test_directory_contract_rejects_missing_file_and_symlink(self):
        for kind in ('missing', 'file', 'symlink'):
            with self.subTest(kind=kind), tempfile.TemporaryDirectory() as d:
                root = Path(d)
                for relative in m.REQUIRED_DIRECTORIES:
                    if relative != 'stream/markers':
                        (root / relative).mkdir(parents=True, exist_ok=True)
                leaf = root / 'stream/markers'
                if kind == 'file':
                    leaf.write_bytes(b'not a directory')
                elif kind == 'symlink':
                    leaf.symlink_to('../plain/markers', target_is_directory=True)
                with self.assertRaises(OSError):
                    m.verify_required_directories(root)
                if kind != 'missing':
                    with m.direct.directory(root) as fd:
                        with self.assertRaises(OSError):
                            m.create_required_directories(fd)

    def test_directory_contract_rejects_nonempty_markers(self):
        with tempfile.TemporaryDirectory() as d:
            with m.direct.directory(d) as fd:
                m.create_required_directories(fd)
            (Path(d) / 'plain/markers/unexpected').write_bytes(b'fixture')
            with self.assertRaises(ValueError):
                m.verify_required_directories(d)

    def domain_reject(self, mutate, message, streamed=False):
        project = copy.deepcopy(self.stream if streamed else self.plain)
        mutate(project)
        with self.assertRaisesRegex(ValueError, message):
            fixture_domain(project)

    def test_domain_positive_pending_producers_not_compiled_records(self):
        plain, streamed = fixture_domain(self.plain), fixture_domain(self.stream)
        media = {'codecs', 'import_policies', 'import_reports', 'quality_reports', 'blob'}
        self.assertTrue(media <= plain)
        self.assertEqual({'chunks', 'seeks'}, set(streamed - plain))
        self.assertTrue(all(table not in self.plain for table in plain))
        self.assertTrue(self.original['transitions'] and self.original['fills'])
        self.assertNotIn('transitions', self.plain)
        self.assertNotIn('fills', self.plain)

    def test_domain_unused_transition_capability_missing_exact_tables(self):
        for streamed in (False, True):
            with self.subTest(streamed=streamed):
                self.domain_reject(lambda p: p['required_capabilities'].append('transitions'),
                                   r'^missing required tables: fills,transitions$', streamed)

    def test_domain_mandatory_authored_tables_and_media_preconditions(self):
        for table in ('sounds', 'states', 'themes', 'segments', 'selectors', 'layers', 'tempos', 'cues', 'buses', 'platforms'):
            with self.subTest(table=table):
                self.domain_reject(lambda p: p.update({table: []}), 'missing required tables:.*' + table)
        self.domain_reject(lambda p: p['sounds'][0].pop('source_import'), 'missing required tables:.*codecs')
        self.domain_reject(lambda p: p['sounds'][0].update(source='../escape.wav'), 'missing required tables:.*codecs')

    def test_domain_capability_reverse_direction_and_storage(self):
        for capability in ('core', 'tempo', 'selection', 'bus'):
            with self.subTest(capability=capability):
                self.domain_reject(lambda p: p['required_capabilities'].remove(capability), 'undeclared capability:')
        self.domain_reject(lambda p: p['required_capabilities'].remove('streaming'), 'storage capability', True)
        self.domain_reject(lambda p: p.update(transitions=[{'id': 'dormant'}]), 'undeclared capability: transitions')
        self.domain_reject(lambda p: p.update(stingers=[{'id': 'not-runtime-sfx'}]), 'undeclared capability: stingers')

    def test_domain_dangling_authored_references(self):
        for field in ('initial_state', 'profile'):
            with self.subTest(field=field):
                self.domain_reject(lambda p: p.update({field: 'absent'}), 'reference:')
        for table, field in (('states', 'theme'), ('states', 'selector'), ('themes', 'initial_segment'),
                             ('segments', 'theme'), ('segments', 'tempo'), ('candidates', 'segment'),
                             ('layers', 'segment'), ('layers', 'sound'), ('layers', 'bus'), ('cues', 'segment')):
            with self.subTest(table=table, field=field):
                self.domain_reject(lambda p: p[table][0].update({field: 'absent'}), 'reference:')

    def test_domain_ranges_and_fixed_candidate_count(self):
        for table, field in (('segments', 'layers'), ('segments', 'cues'), ('selectors', 'candidates'), ('tempos', 'spans')):
            for first in (1, -1, True):
                with self.subTest(table=table, field=field, first=first):
                    self.domain_reject(lambda p: p[table][0][field].update(first=first), 'range:|integer type/range')
        self.domain_reject(lambda p: p['candidates'].append(copy.deepcopy(p['candidates'][0])), 'fixture count: candidates')

    def test_domain_types_tempo_loop_and_required_mono(self):
        mutations = [
            (lambda p: p['layers'][0].update(required=1), 'required layer bool'),
            (lambda p: p['layers'][0].update(required=False), 'required layer bool'),
            (lambda p: p['layers'][0].update(source_start=1), 'source start'),
            (lambda p: p['layers'][0].update(gain_db=float('nan')), 'unity finite gain'),
            (lambda p: p['sounds'][0].update(channels=True), 'integer type/range'),
            (lambda p: p['sounds'][0].update(layout='stereo'), 'sound layout'),
            (lambda p: p['sounds'][0]['source_import']['loop'].update(end=383999), 'source import loop'),
            (lambda p: p['sounds'][0]['source_import'].update(source_hash='0'*64), 'original source hash'),
            (lambda p: p['tempo_spans'][0].update(end_tick=15359), 'tempo duration'),
            (lambda p: p['tempos'][0].update(loop_present=1), 'tempo loop bool'),
            (lambda p: p['selectors'][0].update(kind='shuffle'), 'selector kind'),
            (lambda p: p['segments'][0].update(storage='invalid'), 'storage capability'),
            (lambda p: p['segments'][0].update(loop_end=383999), 'segment loop'),
            (lambda p: p['segments'][0].update(fallback_segment='explore-loop'), 'optional default contract'),
        ]
        for mutate, reason in mutations:
            with self.subTest(reason=reason):
                self.domain_reject(mutate, reason)

    def test_domain_rule_version_pins_and_unchanged_name_hash(self):
        checked = m.verify_source()
        pinned = {row['path'] for row in checked['manifest']['pinned_dependencies']}
        self.assertTrue(set(m.DOMAIN_RULE_SOURCES) <= pinned)
        self.assertEqual(8, len(m.DOMAIN_RULE_SOURCES))
        order = ('sounds', 'states', 'themes', 'segments', 'selectors', 'layers', 'tempos', 'cues', 'buses')
        for project in (self.plain, self.stream):
            names = [r['id'] for table in order for r in project[table]]
            self.assertEqual(16, len(set(names)))
            self.assertEqual(m.PROFILE['profile_hash'], project['platforms'][0]['profile_hash'])

    def test_real_release_resident_profile_equality(self):
        # Read pinned source data only: no production module import or execution.
        checked = m.verify_source()
        row = next(r for r in checked['manifest']['pinned_dependencies']
                   if r['path'] == m.STREAM_PROFILE_SOURCE)
        data = m.direct.read_file(m.REPOSITORY / row['path'], m.SOURCE_BUDGET)
        m.direct.check_record(row, data)
        source = data.decode()
        self.assertEqual(1, len(re.findall(r'^pub const release_profile: StreamCapacityProfile = \.\{\};$', source, re.M)))
        definitions = re.findall(r'^    resident_limit_bytes: u64 = ([0-9]+(?: \* [0-9]+)*),$', source, re.M)
        self.assertEqual(1, len(definitions))
        release_limit = 1
        for factor in definitions[0].split(' * '):
            release_limit *= int(factor)
        self.assertEqual(16777216, release_limit)
        for project in (self.plain, self.stream):
            profile = project['platforms'][0]
            domain_require(profile['resident_limit_bytes'] == release_limit, 'release resident profile mismatch')
            old = copy.deepcopy(profile)
            old['resident_limit_bytes'] = 8388608
            with self.assertRaisesRegex(ValueError, 'release resident profile mismatch'):
                domain_require(old['resident_limit_bytes'] == release_limit, 'release resident profile mismatch')
            self.assertEqual(8388608, profile['max_blob_bytes'])
            self.assertEqual(16777216, profile['max_bank_bytes'])
        self.assertEqual(131072, m.SOURCE_BUDGET)
        self.assertEqual(8388608, m.STAGED_BUDGET)

    def test_fixture_storage_decisions_old_and_release_resident_limits(self):
        # Narrow arithmetic projection of pinned music_schema.storageDecision;
        # not a real producer result or a fabricated bank/storage report.
        for limit in (8388608, 16777216):
            for project, expected in ((self.plain, 'resident'), (self.stream, 'streaming')):
                with self.subTest(limit=limit, expected=expected):
                    segment = project['segments'][0]
                    sounds = {s['id']: s for s in project['sounds']}
                    decoded = sum((sounds[layer['sound']]['source_import']['loop']['end'] -
                                   sounds[layer['sound']]['source_import']['loop']['start']) *
                                  sounds[layer['sound']]['channels'] * 4 for layer in project['layers'])
                    self.assertEqual(6144000, decoded)
                    requested = segment['storage']
                    storage = 'streaming' if decoded > limit else requested
                    forced = decoded > limit and requested == 'resident'
                    self.assertEqual(expected, storage)
                    self.assertFalse(forced)
                    self.assertNotIn('emergency', segment)
        # A strict > threshold is material: resident exceeds limit by one byte.
        decoded, requested, limit = 6144000, 'resident', 6143999
        self.assertEqual('streaming', 'streaming' if decoded > limit else requested)
        self.assertTrue(decoded > limit and requested == 'resident')

    def test_release_platform_typed_hash_independent_u64le(self):
        # Independent schema declaration order, not dict insertion order or a
        # compiled-bank hash. No profile_hash bytes enter this hash domain.
        fields = ('resident_limit_bytes', 'max_bank_bytes', 'max_blob_bytes', 'max_chunk_bytes',
                  'max_table_records', 'max_grid_entries', 'max_tempo_spans', 'max_logic_instructions',
                  'max_logic_stack', 'max_planner_phases', 'max_planner_candidates', 'max_fill_steps',
                  'max_required_chunks', 'planner_minimum_window_frames')
        for project in (self.plain, self.stream):
            profile = project['platforms'][0]
            identity = 14695981039346656037
            for byte in profile['id'].encode('utf-8'):
                identity = ((identity ^ byte) * 1099511628211) & ((1 << 64) - 1)
            values = (identity, 16, *(profile[name] for name in fields))
            result = hashlib.sha256(b'BUGU-VOICE-PLATFORM-BINDING-V1' +
                                    b''.join(struct.pack('<Q', value) for value in values)).hexdigest()
            self.assertEqual(14721460969189961702, identity)
            self.assertEqual('910d13ebf82ac075479f619e006b4a4c9497892db283e3bb2c04130bfc369caf', result)
            self.assertEqual(profile['profile_hash'], result)

if __name__ == '__main__':
    unittest.main()
