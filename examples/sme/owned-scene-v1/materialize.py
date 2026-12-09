#!/usr/bin/env python3
"""Stage four original licensed combat stems; no generation or bank compilation."""
import argparse
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import sys
import tomllib
import wave

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
RELATIVE = 'examples/sme/owned-scene-v1'
SOURCE_BUDGET = 128 * 1024
STAGED_BUDGET = 4 * 1024 * 1024
AUDIO_BYTES = 3072176
SELECTED = tuple('combat-' + n for n in ('harmony', 'bass', 'motif', 'percussion'))
REQUIRED_DIRECTORIES = ('audio', 'markers')
SOURCE_NAMES = ('combat-project.toml', 'materialize.py', 'test_source.py')
BASE_RELATIVE = 'examples/sme/owned-stage-v1'
BASE_SHA = 'adcb7c115f49bb44f9c11da8a7d342e3c51352dc6c967aee0a5be8023e7a425e'
BASE_PATH = HERE.parent / 'owned-stage-v1/materialize.py'
if hashlib.sha256(BASE_PATH.read_bytes()).hexdigest() != BASE_SHA:
    raise ImportError('audited owned-stage materializer changed')
spec = importlib.util.spec_from_file_location('lantern_scene_base', BASE_PATH)
if spec is None or spec.loader is None:
    raise ImportError('owned-stage materializer unavailable')
base = importlib.util.module_from_spec(spec)
bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    spec.loader.exec_module(base)
finally:
    sys.dont_write_bytecode = bytecode
direct = base.direct
require, digest, encoded_json = base.require, base.digest, base.encoded_json


def rename_scene(value, old, new):
    if isinstance(value, str):
        return new + value[len(old):] if value == old or value.startswith(old + '-') or value.startswith(old + '/') else value.replace('audio/' + old + '-', 'audio/' + new + '-')
    if isinstance(value, list):
        return [rename_scene(v, old, new) for v in value]
    if isinstance(value, dict):
        return {k: rename_scene(v, old, new) for k, v in value.items()}
    return value


def expected_project(stream_project, selected):
    project = rename_scene(stream_project, 'explore', 'combat')
    project['generation'] = 202
    for sound, asset in zip(project['sounds'], selected):
        require(sound['id'] == asset['logical_id'], 'combat asset order changed')
        sound['source_import']['source_hash'] = asset['sha256']
    return project


def validate_project(project, stream_project, selected):
    require(project == expected_project(stream_project, selected), 'combat differs from exact audited streaming reduction')
    order = ('sounds', 'states', 'themes', 'segments', 'selectors', 'layers', 'tempos', 'cues', 'buses')
    names = [row['id'] for table in order for row in project[table]]
    require(len(names) == len(set(names)) == 16 and base.PROFILE_ID not in names, 'platform name-index contract changed')
    require(project['platforms'] == [base.PROFILE], 'shared typed platform changed')


def verify_source(repository=REPOSITORY):
    audited = base.verify_source(repository)
    raw = direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)
    manifest = json.loads(raw)
    require(manifest['schema'] == 'bugu.sme.owned-scene-source-package/v1', 'manifest schema')
    require(manifest['budget_bytes'] == SOURCE_BUDGET and manifest['staged_budget_bytes'] == STAGED_BUDGET and manifest['audio_bytes'] == AUDIO_BYTES, 'budget mismatch')
    require(manifest['required_directories'] == list(REQUIRED_DIRECTORIES), 'directory contract')
    require(manifest['generated_bank_sha256'] is None and manifest['runtime_verified'] is False, 'source cannot claim execution')
    sources = {}; total = len(raw)
    for row in manifest['files']:
        path = row['path']
        require(path in {RELATIVE + '/' + n for n in SOURCE_NAMES} and path not in sources, 'source inventory')
        data = direct.read_file(repository / path, SOURCE_BUDGET)
        direct.check_record(row, data); sources[path] = data; total += len(data)
    require(set(sources) == {RELATIVE + '/' + n for n in SOURCE_NAMES}, 'missing source')
    require(total == manifest['package_bytes'] and total <= SOURCE_BUDGET, 'source bytes')
    dependencies = {BASE_RELATIVE + '/' + n for n in ('materialize.py', 'test_source.py', 'stream-project.toml', 'source-package-v1.json')}
    dependencies.update(('examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md', 'LICENSE'))
    seen = set()
    for row in manifest['pinned_dependencies']:
        path = row['path']; require(path in dependencies and path not in seen, 'dependency path')
        seen.add(path); direct.check_record(row, direct.read_file(repository / path, SOURCE_BUDGET))
    require(seen == dependencies, 'dependency inventory')
    selected = [a for name in SELECTED for a in audited['foundation']['assets'] if a['logical_id'] == name]
    require(len(selected) == 4 and selected == manifest['selected_assets'], 'combat inventory')
    require(sum(a['bytes'] for a in selected) == AUDIO_BYTES and all(a['bytes'] == 768044 and a['frames'] == 384000 and a['license'] == 'MIT' for a in selected), 'combat budget/license')
    stream_project = tomllib.loads(audited['source'][BASE_RELATIVE + '/stream-project.toml'].decode())
    project = tomllib.loads(sources[RELATIVE + '/combat-project.toml'].decode())
    validate_project(project, stream_project, selected)
    return dict(manifest=manifest, sources=sources, selected=selected, foundation=audited['foundation'], project=project, stream_project=stream_project)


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
    payload = {'project.toml': checked['sources'][RELATIVE + '/combat-project.toml']}
    for asset in checked['selected']:
        name = 'audio/' + asset['logical_id'] + '.wav'
        base.verify_wav(audio[name], asset); payload[name] = audio[name]
    for name in ('LICENSE', 'examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md'):
        payload[name.removeprefix('examples/sme/')] = direct.read_file(repository / name, SOURCE_BUDGET)
    require(sum(len(v) for k, v in payload.items() if k.endswith('.wav')) == AUDIO_BYTES, 'audio bytes')
    receipt = dict(schema='bugu.sme.owned-scene-materialization/v1', source_package_sha256=digest(direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)),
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
            checked = verify_source(); result = dict(source_contract='passed', source_bytes=checked['manifest']['package_bytes'], compiler_executed=False, runtime_executed=False)
        else:
            require(args.audio_dir is not None and args.output_dir is not None, 'audio/output required')
            result = materialize(args.audio_dir, args.output_dir)
        print(json.dumps(result)); return 0
    except (ValueError, KeyError, TypeError, OSError, wave.Error) as error:
        print('owned-scene materialization failed: ' + str(error), file=sys.stderr); return 1

if __name__ == '__main__':
    raise SystemExit(main())
