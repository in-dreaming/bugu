#!/usr/bin/env python3
"""Bounded licensed Lantern input copy only. Never compiles or patches a bank."""
from __future__ import annotations
import argparse
import copy
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import struct
import stat
import sys
import tomllib
import wave

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
RELATIVE = 'examples/sme/owned-stage-v1'
SOURCE_BUDGET = 128 * 1024
STAGED_BUDGET = 8 * 1024 * 1024
SELECTED_AUDIO_BYTES = 3168220
STAGED_AUDIO_BYTES = 6240396
REQUIRED_DIRECTORIES = ('plain/audio', 'plain/markers', 'stream/audio', 'stream/markers')
SOURCE_NAMES = ('plain-project.toml', 'stream-project.toml', 'materialize.py', 'test_source.py')
SELECTED = tuple('explore-' + s for s in ('harmony', 'bass', 'motif', 'percussion')) + ('stinger-resolve',)
DOMAIN_RULE_SOURCES = ('src/assets/music_schema.zig', 'src/assets/music_bank.zig', 'tools/sme_compiler/schema.zig', 'tools/sme_compiler/media_pipeline.zig', 'tools/sme_compiler/tempo.zig', 'tools/sme_compiler/selection.zig', 'tools/sme_compiler/buses.zig', 'tools/sme_authoring/core/pipeline.zig')
STREAM_PROFILE_SOURCE = 'src/streaming/prefetch.zig'
DIRECT_PATH = HERE.parent / 'stream-direct-v1/materialize.py'
DIRECT_SHA = '97cc8d017315fe54a795563631613784882a1464717b5aa72ea5c8dc2749cb36'
# Reuse existing audited descriptor-relative no-follow reads/exclusive writes.
# Verify bytes before import; source verification below also binds its manifest.
if hashlib.sha256(DIRECT_PATH.read_bytes()).hexdigest() != DIRECT_SHA:
    raise ImportError('pinned stream-direct materializer changed')
_spec = importlib.util.spec_from_file_location('lantern_owned_direct', DIRECT_PATH)
if _spec is None or _spec.loader is None:
    raise ImportError('stream-direct materializer unavailable')
direct = importlib.util.module_from_spec(_spec)
_bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    _spec.loader.exec_module(direct)
finally:
    sys.dont_write_bytecode = _bytecode
require, digest, encoded_json = direct.require, direct.digest, direct.encoded_json
PROFILE_ID = 'lantern-owned-stage-v1'
# Exact schema.Platform field declaration order, excluding key/profile_hash.
PLATFORM_FIELDS = {
    'resident_limit_bytes': 16777216, 'max_bank_bytes': 16777216,
    'max_blob_bytes': 8388608, 'max_chunk_bytes': 262144,
    'max_table_records': 4096, 'max_grid_entries': 1048576,
    'max_tempo_spans': 65536, 'max_logic_instructions': 4096,
    'max_logic_stack': 64, 'max_planner_phases': 64,
    'max_planner_candidates': 4096, 'max_fill_steps': 16,
    'max_required_chunks': 256, 'planner_minimum_window_frames': 512,
}

def platform_hash() -> str:
    """Typed source hash, NOT a guessed bank hash or a postcompile patch.

    schema.zig lowers Tables in order. This exact reduced source has sixteen
    unique named rows before its platform: sounds4, state1, theme1, segment1,
    selector1, layers4, tempo1, cues2, bus1. Names are identical in both projects.
    The eventual demo/oracle must recheck actual platformHash after normal build.
    """
    stable_id = 14695981039346656037
    for byte in PROFILE_ID.encode():
        stable_id = ((stable_id ^ byte) * 1099511628211) & ((1 << 64) - 1)
    values = (stable_id, 16, *PLATFORM_FIELDS.values())
    return digest(b'BUGU-VOICE-PLATFORM-BINDING-V1' + b''.join(struct.pack('<Q', n) for n in values))

PROFILE = {'id': PROFILE_ID, 'profile_hash': platform_hash(), **PLATFORM_FIELDS}

def expected_project(original: dict, streamed: bool) -> dict:
    keep = {
        'themes': ('lantern',), 'buses': ('music',), 'tempos': ('four-bars-120',),
        'tempo_spans': ('steady-120',), 'sounds': SELECTED[:4],
        'states': ('explore',), 'selectors': ('explore-fixed',),
        'candidates': ('explore-choice',), 'segments': ('explore-loop',),
        'layers': tuple(n + '-layer' for n in SELECTED[:4]),
        'cues': ('explore-entry', 'explore-exit'),
    }
    result = {k: copy.deepcopy(original[k]) for k in ('schema', 'initial_state')}
    result.update(generation=201 if streamed else 200, profile=PROFILE_ID,
                  platforms=[PROFILE.copy()], required_capabilities=['core', 'tempo', 'selection', 'bus'] + (['streaming'] if streamed else []))
    for table, names in keep.items():
        result[table] = [copy.deepcopy(row) for row in original[table] if row['id'] in names]
        require(tuple(r['id'] for r in result[table]) == names, 'foundation order/identity changed: ' + table)
    result['segments'][0]['storage'] = 'streaming' if streamed else 'resident'
    return result


def validate_projects(original: dict, plain: dict, streamed: dict) -> None:
    require(plain == expected_project(original, False), 'plain differs from exact licensed reduction')
    require(streamed == expected_project(original, True), 'stream differs from exact licensed reduction')
    require(plain['platforms'] == streamed['platforms'] == [PROFILE], 'common platform required')
    require(len(plain['sounds']) == len(plain['layers']) == 4, 'exact four tracks required')
    require(all(layer['required'] and layer['gain_db'] == 0 for layer in plain['layers']), 'four required unity-gain layers required')
    # The same name interning order is part of the typed voice-admission hash.
    order = ('sounds', 'states', 'themes', 'segments', 'selectors', 'layers', 'tempos', 'cues', 'buses')
    names = [row['id'] for table in order for row in plain[table]]
    require(len(names) == len(set(names)) == 16 and PROFILE_ID not in names, 'platform name-index contract changed')


def verify_source(repository: Path = REPOSITORY) -> dict:
    manifest_bytes = direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)
    manifest = json.loads(manifest_bytes)
    require(manifest['schema'] == 'bugu.sme.owned-stage-source-package/v1', 'wrong manifest')
    require(manifest['budget_bytes'] == SOURCE_BUDGET and manifest['staged_project_budget_bytes'] == STAGED_BUDGET, 'budget changed')
    require(manifest['required_directories'] == list(REQUIRED_DIRECTORIES), 'required directory contract changed')
    require(manifest['selected_audio_bytes'] == SELECTED_AUDIO_BYTES and manifest['staged_audio_bytes'] == STAGED_AUDIO_BYTES, 'audio budgets changed')
    require(manifest['generated_banks'] is None and manifest['runtime_verified'] is False, 'source package must not claim generated qualification')
    source = {}; total = len(manifest_bytes)
    for row in manifest['files']:
        path = row['path']
        require(path in {RELATIVE + '/' + n for n in SOURCE_NAMES} and path not in source, 'unexpected source inventory')
        data = direct.read_file(repository / path, SOURCE_BUDGET); direct.check_record(row, data)
        source[path] = data; total += len(data)
    require(set(source) == {RELATIVE + '/' + n for n in SOURCE_NAMES}, 'source inventory incomplete')
    require(total == manifest['package_bytes'] and total <= SOURCE_BUDGET, 'source budget/size mismatch')
    dependencies = {
        'examples/sme/stream-direct-v1/materialize.py', 'examples/sme/stream-direct-v1/source-package-v1.json',
        'examples/sme/package-manifest.json', 'examples/sme/assets/generate.py', 'examples/sme/assets/score.json',
        'examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md', 'LICENSE'}
    dependencies.update(DOMAIN_RULE_SOURCES)
    dependencies.add(STREAM_PROFILE_SOURCE)
    seen = set()
    for row in manifest['pinned_dependencies']:
        path = row['path']
        require(path in dependencies and path not in seen, 'invalid/duplicate dependency path')
        seen.add(path)
        data = direct.read_file(repository / path, SOURCE_BUDGET); direct.check_record(row, data)
    require(seen == dependencies, 'dependency inventory changed')
    foundation = direct.verify_source(repository)  # Existing source-only verifier; no WAVs/CLI/runtime.
    original = tomllib.loads(direct.read_file(repository / 'examples/sme/project.toml', SOURCE_BUDGET).decode())
    plain = tomllib.loads(source[RELATIVE + '/plain-project.toml'].decode())
    streamed = tomllib.loads(source[RELATIVE + '/stream-project.toml'].decode())
    validate_projects(original, plain, streamed)
    selected = [a for name in SELECTED for a in foundation['assets'] if a['logical_id'] == name]
    require(len(selected) == 5 and selected == manifest['selected_assets'], 'selected asset inventory changed')
    require(sum(a['bytes'] for a in selected) == SELECTED_AUDIO_BYTES, 'selected audio total changed')
    require(selected[-1]['frames'] == 48000 and all(a['frames'] == 384000 for a in selected[:4]), 'frame contract changed')
    return dict(manifest=manifest, foundation=foundation, source=source, selected=selected, source_bytes=total)


def verify_wav(data: bytes, asset: dict) -> None:
    direct.check_record(asset, data)
    with wave.open(io.BytesIO(data), 'rb') as wav:
        require((wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes(), wav.getcomptype()) ==
                (1, 2, 48000, asset['frames'], 'NONE'), 'expected original mono48k PCM16 WAV')
        pcm = wav.readframes(asset['frames'] + 1)
        require(len(pcm) == asset['frames'] * 2 and not wav.readframes(1), 'WAV frame payload mismatch')


def create_required_directories(root_fd: int) -> None:
    """Create fixed project layout without following any output symlink."""
    for relative in REQUIRED_DIRECTORIES:
        fd = os.dup(root_fd)
        try:
            for part in relative.split('/'):
                try:
                    os.mkdir(part, dir_fd=fd)
                except FileExistsError:
                    pass
                child = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
                os.close(fd)
                fd = child
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required output is not a directory')
        finally:
            os.close(fd)


def verify_required_directories(output_dir: str | Path) -> None:
    """Read back directory type through no-follow traversal; markers stay empty."""
    for relative in REQUIRED_DIRECTORIES:
        with direct.directory(Path(output_dir) / relative) as fd:
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required output is not a directory')
            if relative.endswith('/markers'):
                require(not os.listdir(fd), 'markers directory must remain empty')


def materialize(audio_dir: str | Path, output_dir: str | Path, repository: Path = REPOSITORY) -> dict:
    checked = verify_source(repository)
    # Verify all nineteen original generator outputs with original immutable inventory.
    # Only the selected five logical assets are copied; no new music is synthesized.
    audio = direct.read_audio(audio_dir, checked['foundation']['assets'])
    for asset in checked['selected']: verify_wav(audio['audio/' + asset['logical_id'] + '.wav'], asset)
    payload = {}
    for mode in ('plain', 'stream'):
        payload[mode + '/project.toml'] = checked['source'][RELATIVE + '/' + mode + '-project.toml']
        for asset in checked['selected'][:4]:
            name = 'audio/' + asset['logical_id'] + '.wav'; payload[mode + '/' + name] = audio[name]
    payload['audio/stinger-resolve.wav'] = audio['audio/stinger-resolve.wav']
    for name in ('LICENSE', 'examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md'):
        payload[name.removeprefix('examples/sme/')] = direct.read_file(repository / name, SOURCE_BUDGET)
    require(sum(len(v) for k,v in payload.items() if k.endswith('.wav')) == STAGED_AUDIO_BYTES, 'staged WAV total mismatch')
    receipt = dict(schema='bugu.sme.owned-stage-materialization/v1', scope='verified source copy only; compiler/runtime not executed',
                   source_package_sha256=digest(direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)),
                   selected_original_audio_bytes=SELECTED_AUDIO_BYTES, staged_audio_bytes=STAGED_AUDIO_BYTES,
                   staged_budget_bytes=STAGED_BUDGET, staged_bytes=0, manifest_self_hash_excluded=True,
                   required_directories=list(REQUIRED_DIRECTORIES),
                   profile=PROFILE, compiler_executed=False, runtime_executed=False,
                   files=[dict(path=k, bytes=len(v), sha256=digest(v)) for k,v in sorted(payload.items())])
    while True:
        encoded = encoded_json(receipt); size = sum(map(len,payload.values())) + len(encoded)
        if receipt['staged_bytes'] == size: break
        receipt['staged_bytes'] = size
    require(size <= STAGED_BUDGET, 'staged payload exceeds budget')
    payload['materialization-v1.json'] = encoded
    absolute, parts = direct.path_parts(output_dir)
    require(len(parts) > 1, 'output parent must be explicit')
    parent = ('/' if absolute else '') + '/'.join(parts[:-1])
    with direct.directory(parent) as parent_fd:
        os.mkdir(parts[-1], dir_fd=parent_fd)
        root_fd = os.open(parts[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            create_required_directories(root_fd)
            for name, data in sorted(payload.items()): direct.write_at(root_fd, name, data)
        finally: os.close(root_fd)
    verify_required_directories(output_dir)
    for name,data in payload.items():
        require(direct.read_file(Path(output_dir) / name, max(1,len(data))) == data, 'copy readback mismatch')
    return receipt


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-source-only', action='store_true')
    parser.add_argument('--audio-dir', help='exact nineteen original generator WAVs; only five selected')
    parser.add_argument('--output-dir', help='fresh explicit directory, no overwrite')
    args = parser.parse_args()
    try:
        if args.verify_source_only:
            require(args.audio_dir is None and args.output_dir is None, 'source-only takes no audio/output')
            result = verify_source(); print(json.dumps(dict(source_contract='passed', source_bytes=result['source_bytes'], compiler_executed=False, runtime_executed=False)))
        else:
            require(args.audio_dir is not None and args.output_dir is not None, '--audio-dir and --output-dir required')
            result = materialize(args.audio_dir, args.output_dir); print(json.dumps(dict(materialized=True, staged_bytes=result['staged_bytes'], compiler_executed=False, runtime_executed=False)))
    except (ValueError,KeyError,TypeError,OSError,wave.Error) as error:
        print('owned-stage materialization failed: ' + str(error), file=sys.stderr); return 1
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
