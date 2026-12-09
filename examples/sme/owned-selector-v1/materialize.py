#!/usr/bin/env python3
"""Copy four original MIT Lantern WAVs for one resident boolean-selector bank.
No generator, compiler, codec or runtime is invoked. The unused zero-step fill
is a source schema requirement, never referenced by either hard-cut path.
"""
import argparse
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tomllib
import wave

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
RELATIVE = 'examples/sme/owned-selector-v1'
BASE_RELATIVE = 'examples/sme/owned-stage-v1'
SOURCE_BUDGET = 128 * 1024
STAGED_BUDGET = 4 * 1024 * 1024
AUDIO_BYTES = 3072176
DECODED_BYTES = 6144000
SELECTED = ('explore-harmony', 'explore-percussion', 'combat-harmony', 'combat-percussion')
REQUIRED_DIRECTORIES = ('audio', 'markers')
SOURCE_NAMES = ('project.toml', 'materialize.py', 'test_source.py', 'SOURCE-CONTRACT.json')
BASE_SHA = 'adcb7c115f49bb44f9c11da8a7d342e3c51352dc6c967aee0a5be8023e7a425e'
BASE_PATH = HERE.parent / 'owned-stage-v1/materialize.py'
if hashlib.sha256(BASE_PATH.read_bytes()).hexdigest() != BASE_SHA:
    raise ImportError('audited materializer changed')
spec = importlib.util.spec_from_file_location('lantern_selector_base', BASE_PATH)
base = importlib.util.module_from_spec(spec)
bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    spec.loader.exec_module(base)
finally:
    sys.dont_write_bytecode = bytecode
direct = base.direct
require, digest, encoded_json = base.require, base.digest, base.encoded_json
# Exact fixture-only expected authored graph, not a replacement domain compiler.
# Constructed from the valid owned-stage resident source plus the mature
# runtime-context graph schema. Real compiler/loader evidence remains pending.
EXPECTED_PROJECT = {'schema': 'bugu.music.source/v1',
 'profile': 'lantern-owned-stage-v1',
 'generation': 204,
 'initial_state': 'explore',
 'required_capabilities': ['core', 'tempo', 'selection', 'logic', 'transitions', 'bus'],
 'platforms': [{'id': 'lantern-owned-stage-v1',
                'profile_hash': 'e820f315313b59a75f60620aa8d78237d60a01e44d6444f14b5fe71ca278b4d1',
                'resident_limit_bytes': 16777216,
                'max_bank_bytes': 16777216,
                'max_blob_bytes': 8388608,
                'max_chunk_bytes': 262144,
                'max_table_records': 4096,
                'max_grid_entries': 1048576,
                'max_tempo_spans': 65536,
                'max_logic_instructions': 4096,
                'max_logic_stack': 64,
                'max_planner_phases': 64,
                'max_planner_candidates': 4096,
                'max_fill_steps': 16,
                'max_required_chunks': 256,
                'planner_minimum_window_frames': 512}],
 'themes': [{'id': 'lantern', 'initial_segment': 'explore-loop'}],
 'buses': [{'id': 'music', 'layout': 'mono', 'channel_mask': 4}],
 'tempos': [{'id': 'four-bars-120',
             'ppq': 960,
             'spans': {'first': 0, 'count': 1},
             'loop_present': True,
             'loop_start_tick': 0,
             'loop_end_tick': 15360}],
 'tempo_spans': [{'id': 'steady-120',
                  'end_tick': 15360,
                  'start_milli_bpm': 120000,
                  'end_milli_bpm': 120000,
                  'numerator': 4,
                  'denominator': 4}],
 'sounds': [{'id': 'explore-harmony',
             'source': 'audio/explore-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'explore-percussion',
             'source': 'audio/explore-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-harmony',
             'source': 'audio/combat-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-percussion',
             'source': 'audio/combat-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}}],
 'states': [{'id': 'explore', 'theme': 'lantern', 'selector': 'explore-fixed'},
            {'id': 'combat', 'theme': 'lantern', 'selector': 'combat-conditional'}],
 'selectors': [{'id': 'explore-fixed', 'kind': 'fixed', 'candidates': {'first': 0, 'count': 1}},
               {'id': 'combat-conditional', 'kind': 'condition', 'candidates': {'first': 1, 'count': 2}}],
 'candidates': [{'id': 'explore-choice', 'segment': 'explore-loop'},
                {'id': 'combat-harmony-choice',
                 'segment': 'combat-harmony-loop',
                 'condition': 'melodic-true',
                 'authored_order': 0},
                {'id': 'combat-percussion-choice',
                 'segment': 'combat-percussion-loop',
                 'condition': 'melodic-false',
                 'authored_order': 1}],
 'segments': [{'id': 'explore-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'resident',
               'layers': {'first': 0, 'count': 2},
               'cues': {'first': 0, 'count': 2},
               'loop_start': 0,
               'loop_end': 384000},
              {'id': 'combat-harmony-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'resident',
               'layers': {'first': 2, 'count': 1},
               'cues': {'first': 2, 'count': 1},
               'loop_start': 0,
               'loop_end': 384000},
              {'id': 'combat-percussion-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'resident',
               'layers': {'first': 3, 'count': 1},
               'cues': {'first': 3, 'count': 1},
               'loop_start': 0,
               'loop_end': 384000}],
 'layers': [{'id': 'explore-harmony-layer',
             'segment': 'explore-loop',
             'sound': 'explore-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'explore-percussion-layer',
             'segment': 'explore-loop',
             'sound': 'explore-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-harmony-layer',
             'segment': 'combat-harmony-loop',
             'sound': 'combat-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-percussion-layer',
             'segment': 'combat-percussion-loop',
             'sound': 'combat-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True}],
 'cues': [{'id': 'explore-entry', 'segment': 'explore-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'explore-exit', 'segment': 'explore-loop', 'kind': 'exit', 'tick': 3840},
          {'id': 'combat-harmony-entry', 'segment': 'combat-harmony-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'combat-percussion-entry', 'segment': 'combat-percussion-loop', 'kind': 'entry', 'tick': 0}],
 'parameters': [{'id': 'selector-unused-parameter'}],
 'contexts': [{'id': 'combat-melodic', 'kind': 'boolean', 'initial_integer': 0}],
 'logic': [{'id': 'melodic-true', 'instructions': {'first': 0, 'count': 2}},
           {'id': 'melodic-false', 'instructions': {'first': 2, 'count': 3}}],
 'instructions': [{'id': 'true-load', 'op': 'load_context', 'reference': 'combat-melodic'},
                  {'id': 'true-return', 'op': 'return_bool'},
                  {'id': 'false-load', 'op': 'load_context', 'reference': 'combat-melodic'},
                  {'id': 'false-not', 'op': 'not_op'},
                  {'id': 'false-return', 'op': 'return_bool'}],
 'fills': [{'id': 'selector-unused-zero-step',
            'source_exit': 'explore-exit',
            'target_entry': 'combat-harmony-entry',
            'steps': {'first': 0, 'count': 0}}],
 'transitions': [{'id': 'explore-to-combat',
                  'from': 'explore',
                  'to': 'combat',
                  'selector': 'combat-conditional',
                  'source_exit': 'explore-exit',
                  'target_entry': 'combat-harmony-entry',
                  'sync': 'next_bar',
                  'fallback': 'next_boundary',
                  'compatibility': 24,
                  'fade_ticks': 0,
                  'overlap_frames': 0,
                  'paths': {'first': 0, 'count': 2}}],
 'transition_paths': [{'id': 'explore-to-harmony',
                       'transition': 'explore-to-combat',
                       'source_exit': 'explore-exit',
                       'target_entry': 'combat-harmony-entry',
                       'handoff': 'hard_cut'},
                      {'id': 'explore-to-percussion',
                       'transition': 'explore-to-combat',
                       'source_exit': 'explore-exit',
                       'target_entry': 'combat-percussion-entry',
                       'handoff': 'hard_cut'}]}

def typed_platform_hash(project):
    # Current schema.Tables named records before platforms, declaration order.
    order = ('sounds','states','parameters','contexts','themes','segments','selectors','layers',
             'transitions','tempos','cues','fills','stingers','logic','curves','buses',
             'sidechains','acoustic_profiles')
    names = [r['id'] for t in order for r in project.get(t, [])]
    require(len(names) == len(set(names)) == 28, 'platform name-index')
    require(project['profile'] not in names and not project.get('strings'), 'platform interning')
    stable_id = 14695981039346656037
    for byte in project['profile'].encode():
        stable_id = ((stable_id ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return digest(b'BUGU-VOICE-PLATFORM-BINDING-V1' + b''.join(struct.pack('<Q', x)
        for x in (stable_id, len(names), *base.PLATFORM_FIELDS.values())))


def validate_project(project):
    require(project == EXPECTED_PROJECT, 'exact resident selector fixture graph')
    require(project['platforms'][0]['profile_hash'] == typed_platform_hash(project), 'typed platform hash')
    require(DECODED_BYTES <= base.PLATFORM_FIELDS['max_blob_bytes'], 'resident blob budget')
    return {'pending_producer_tables': ['strings','string_data','codecs','import_policies',
            'import_reports','quality_reports','blob','beats','bars','anchors','tempo_meters',
            'tempo_queries','tempo_tick_frames'], 'compiler_executed': False}


def verify_source(repository=REPOSITORY):
    audited = base.verify_source(repository)
    raw = direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)
    manifest = json.loads(raw)
    require(manifest['schema'] == 'bugu.sme.owned-selector-source-package/v1', 'manifest schema')
    require(manifest['budget_bytes'] == SOURCE_BUDGET and manifest['staged_budget_bytes'] == STAGED_BUDGET
            and manifest['audio_bytes'] == AUDIO_BYTES and manifest['decoded_bytes'] == DECODED_BYTES, 'budget mismatch')
    require(manifest['required_directories'] == list(REQUIRED_DIRECTORIES), 'directories')
    require(manifest['generated_bank_sha256'] is None and manifest['runtime_verified'] is False, 'pending generation')
    sources = {}; total = len(raw)
    allowed = {RELATIVE + '/' + n for n in SOURCE_NAMES}
    for row in manifest['files']:
        path = row['path']; require(path in allowed and path not in sources, 'source inventory')
        data = direct.read_file(repository / path, SOURCE_BUDGET)
        direct.check_record(row, data); sources[path] = data; total += len(data)
    require(set(sources) == allowed and total == manifest['package_bytes'] and total <= SOURCE_BUDGET, 'source bytes/inventory')
    dependencies = {BASE_RELATIVE + '/' + n for n in ('materialize.py','plain-project.toml','source-package-v1.json')}
    dependencies.update(('examples/sme/LICENSES/assets.toml','examples/sme/LICENSES/NOTICE.md','LICENSE'))
    seen = set()
    for row in manifest['pinned_dependencies']:
        path = row['path']; require(path in dependencies and path not in seen, 'dependency inventory')
        seen.add(path); direct.check_record(row, direct.read_file(repository / path, SOURCE_BUDGET))
    require(seen == dependencies, 'missing dependency')
    selected = [a for n in SELECTED for a in audited['foundation']['assets'] if a['logical_id'] == n]
    require(len(selected) == 4 and selected == manifest['selected_assets'], 'source asset inventory')
    require(sum(a['bytes'] for a in selected) == AUDIO_BYTES and all(a['bytes'] == 768044 and a['frames'] == 384000 and a['license'] == 'MIT' for a in selected), 'source format/license budget')
    project = tomllib.loads(sources[RELATIVE + '/project.toml'].decode())
    validate_project(project)
    for sound, asset in zip(project['sounds'], selected):
        require(sound['id'] == asset['logical_id'] and sound['source_import']['source_hash'] == asset['sha256'], 'source identity')
    contract = json.loads(sources[RELATIVE + '/SOURCE-CONTRACT.json'])
    require(contract['platform_sha256'] == typed_platform_hash(project) and contract['generation'] == 204
            and contract['source_audio_bytes'] == AUDIO_BYTES and contract['resident_pcm_bytes'] == DECODED_BYTES
            and contract['generated_bank_sha256'] is None, 'contract identity/budget')
    return dict(manifest=manifest, sources=sources, selected=selected, foundation=audited['foundation'], project=project)


def create_directories(root_fd):
    for name in REQUIRED_DIRECTORIES:
        os.mkdir(name, dir_fd=root_fd)
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
        try:
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required directory type')
        finally:
            os.close(fd)


def verify_directories(output):
    for name in REQUIRED_DIRECTORIES:
        with direct.directory(Path(output) / name) as fd:
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required directory type')
            if name == 'markers': require(not os.listdir(fd), 'markers must be empty')


def materialize(audio_dir, output_dir, repository=REPOSITORY):
    checked = verify_source(repository)
    # Reuse already-generated original19 WAVs; this routine never synthesizes.
    audio = direct.read_audio(audio_dir, checked['foundation']['assets'])
    payload = {'project.toml': checked['sources'][RELATIVE + '/project.toml']}
    for asset in checked['selected']:
        name = 'audio/' + asset['logical_id'] + '.wav'
        base.verify_wav(audio[name], asset); payload[name] = audio[name]
    for name in ('LICENSE', 'examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md'):
        payload[name.removeprefix('examples/sme/')] = direct.read_file(repository / name, SOURCE_BUDGET)
    require(sum(len(v) for k, v in payload.items() if k.endswith('.wav')) == AUDIO_BYTES, 'audio bytes')
    receipt = dict(schema='bugu.sme.owned-selector-materialization/v1', source_package_sha256=digest(direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)),
                   required_directories=list(REQUIRED_DIRECTORIES), staged_budget_bytes=STAGED_BUDGET, staged_bytes=0,
                   audio_bytes=AUDIO_BYTES, compiler_executed=False, runtime_executed=False, manifest_self_hash_excluded=True,
                   files=[dict(path=k, bytes=len(v), sha256=digest(v)) for k, v in sorted(payload.items())])
    while True:
        encoded = encoded_json(receipt); size = sum(map(len, payload.values())) + len(encoded)
        if receipt['staged_bytes'] == size: break
        receipt['staged_bytes'] = size
    require(size <= STAGED_BUDGET, 'staging budget')
    payload['materialization-v1.json'] = encoded
    absolute, parts = direct.path_parts(output_dir); require(len(parts) > 1, 'explicit output parent required')
    parent = ('/' if absolute else '') + '/'.join(parts[:-1])
    with direct.directory(parent) as parent_fd:
        os.mkdir(parts[-1], dir_fd=parent_fd)
        root_fd = os.open(parts[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            create_directories(root_fd)
            for name, data in sorted(payload.items()): direct.write_at(root_fd, name, data)
        finally:
            os.close(root_fd)
    verify_directories(output_dir)
    for name, data in payload.items():
        require(direct.read_file(Path(output_dir) / name, max(1, len(data))) == data, 'copy readback mismatch')
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-source-only', action='store_true')
    parser.add_argument('--audio-dir'); parser.add_argument('--output-dir')
    args = parser.parse_args()
    try:
        if args.verify_source_only:
            require(args.audio_dir is None and args.output_dir is None, 'source-only arguments')
            checked = verify_source()
            result = dict(source_contract='passed', source_bytes=checked['manifest']['package_bytes'], compiler_executed=False, runtime_executed=False)
        else:
            require(args.audio_dir is not None and args.output_dir is not None, 'audio/output required')
            result = materialize(args.audio_dir, args.output_dir)
        print(json.dumps(result)); return 0
    except (ValueError, KeyError, TypeError, OSError, wave.Error) as error:
        print('owned-selector materialization failed: ' + str(error), file=sys.stderr); return 1

if __name__ == '__main__':
    raise SystemExit(main())
