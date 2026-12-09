#!/usr/bin/env python3
"""Read-only preflight: real retained success inputs and disposable reject vectors.

No synthetic success fixture, replacement project or audio runtime is used.
Usage: script CLI RECIPE.json FRESH_EVIDENCE_DIRECTORY
Every subprocess output and tested input is retained for independent inspection.
The script never builds a bank or executes an audio runtime.
"""
import hashlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys

binary = Path(sys.argv[1]).resolve(strict=True)
source_recipe = Path(sys.argv[2]).resolve(strict=True)
root = Path(sys.argv[3]).resolve()
root.mkdir(parents=True, exist_ok=False)
(root / 'inputs').mkdir()
(root / 'logs').mkdir()
recipe_bytes = source_recipe.read_bytes()
recipe = json.loads(recipe_bytes)
(root / 'inputs/recipe.json').write_bytes(recipe_bytes)
for scene in recipe['scenes']:
    for stem in scene['stems']:
        relative = Path(stem['path'])
        assert not relative.is_absolute() and '..' not in relative.parts
        target = root / 'inputs' / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source_recipe.parent / relative, target)
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


def inventory(path):
    return {p.relative_to(path).as_posix(): sha(p.read_bytes()) for p in path.rglob('*') if p.is_file()}


def no_publication():
    assert {p.name for p in root.iterdir()} <= {'inputs', 'logs', 'reports', 'alias'}
    assert not list(root.rglob('.sme-import-*'))
    assert not list(root.rglob('project.toml'))
    assert not list(root.rglob('*.smebank'))


def run(label, args, expected=0):
    before = inventory(root / 'inputs')
    result = subprocess.run([str(binary), *args], cwd=root, capture_output=True, timeout=90)
    (root / 'logs' / (label + '.stdout')).write_bytes(result.stdout)
    (root / 'logs' / (label + '.stderr')).write_bytes(result.stderr)
    (root / 'logs' / (label + '.argv.json')).write_text(json.dumps(args))
    assert result.returncode == expected, (label, result.returncode, result.stderr.decode(errors='replace'))
    assert inventory(root / 'inputs') == before, label + ': input modified'
    no_publication()
    checks.append(label)
    return result


original_inventory = inventory(root / 'inputs')
passed = json.loads(run('real-prepare-pass', ['check-scene', 'inputs/recipe.json']).stdout)
assert passed['schema'] == 'bugu.sme.stem-preflight/v1'
assert passed['scope'] == 'fixed_scene_inputs_not_published'
assert passed['published'] is False and passed['runtime_executed'] is False
assert passed['recipe_sha256'] == sha(recipe_bytes)
assert passed['source_count'] == 16 and len(passed['sources']) == 16
assert passed['source_bytes'] == sum(s['bytes'] for s in passed['sources'])
for field in ['recipe_sha256', 'project_sha256', 'spec_sha256', 'script_sha256']:
    assert len(passed[field]) == 64 and bytes.fromhex(passed[field])
for i, fact in enumerate(passed['sources']):
    scene = recipe['scenes'][i // 4]
    stem = scene['stems'][i % 4]
    data = (root / 'inputs' / stem['path']).read_bytes()
    assert (fact['scene_index'], fact['stem_index']) == (i // 4, i % 4)
    assert fact['scene'] == scene['name'] and fact['stem'] == stem['name']
    assert fact['original_path'] == stem['path']
    assert fact['path'] == f"audio/stem-{i}-{stem['name']}.wav"
    assert fact['sound'] == f"sound-{i}-{stem['name']}"
    assert fact['sha256'] == sha(data) and fact['bytes'] == len(data)
    assert (fact['sample_rate_hz'], fact['channels'], fact['source_frames']) == (48000, 1, 384000)
assert inventory(root / 'inputs') == original_inventory
(root / 'reports').mkdir()
repeat = json.loads(run('repeat-pass-outside-diagnostics', ['--diagnostics-json', 'reports/pass.json', 'check-scene', 'inputs/recipe.json']).stdout)
assert repeat == passed
report = json.loads((root / 'reports/pass.json').read_bytes())
assert report['success'] and report['outputs'] == []
assert report['diagnostics'][0]['code'] == 'scene.StemsChecked'
assert report['diagnostics'][0]['args']['publication']['payload_published'] is False
for label, args in [
    ('reject-publication-option', ['check-scene', 'inputs/recipe.json', '--into', 'output']),
    ('reject-unsafe-recipe', ['check-scene', '../recipe.json']),
    ('reject-root-recipe', ['check-scene', 'recipe.json']),
    ('reject-extra-operand', ['check-scene', 'inputs/recipe.json', 'extra']),
]:
    assert run(label, args, 2).stdout == b''
for label, report_path in [('reject-inside-diagnostics', 'inputs/report.json'), ('reject-recipe-overwrite', 'inputs/recipe.json')]:
    run(label, ['--diagnostics-json', report_path, 'check-scene', 'inputs/recipe.json'], 4)
(root / 'alias').symlink_to('inputs', target_is_directory=True)
run('reject-symlink-diagnostics', ['--diagnostics-json', 'alias/report.json', 'check-scene', 'inputs/recipe.json'], 4)
assert not (root / 'inputs/report.json').exists()

# Corrupt a disposable copy of one real captured source, preserving the source
# originals. The command must identify that exact slot and create no project.
selected = root / 'inputs' / recipe['scenes'][2]['stems'][1]['path']
original = selected.read_bytes()
assert original[:4] == b'RIFF' and original[8:12] == b'WAVE'
# The retained fixture uses canonical PCM16 WAVE, established before mutation.
assert original[12:16] == b'fmt ' and struct.unpack_from('<I', original, 16)[0] == 16
assert original[36:40] == b'data' and struct.unpack_from('<HH', original, 20) == (1, 1)
assert struct.unpack_from('<H', original, 34)[0] == 16

def altered_rate(rate):
    data = bytearray(original)
    struct.pack_into('<I', data, 24, rate)
    struct.pack_into('<I', data, 28, rate * 2)
    return bytes(data)

short = bytearray(original[:-2])
struct.pack_into('<I', short, 4, len(short) - 8)
struct.pack_into('<I', short, 40, len(short) - 44)
stereo = bytearray(original)
struct.pack_into('<H', stereo, 22, 2)
struct.pack_into('<I', stereo, 28, 48000 * 4)
struct.pack_into('<H', stereo, 32, 4)
for label, data, expected_reason in [
    ('reject-non-wave-exact-slot', b'not WAV', 'riff_wave_required'),
    ('reject-truncated-wave-exact-slot', original[:12], 'InvalidWav'),
    ('reject-wrong-rate-exact-slot', altered_rate(44100), None),
    ('reject-short-frame-count-exact-slot', bytes(short), None),
    ('reject-stereo-exact-slot', bytes(stereo), None),
    ('reject-high-rate-native-facts', altered_rate(96000), 'media_fixed_profile_mismatch'),
]:
    selected.write_bytes(data)
    result = run(label, ['--diagnostics-json', f'reports/{label}.json', 'check-scene', 'inputs/recipe.json'], 3)
    assert result.stdout == b''
    rejected = json.loads((root / f'reports/{label}.json').read_bytes())
    d = rejected['diagnostics'][0]
    assert d['code'] == 'scene.StemPreflightRejected'
    assert d['args']['field'] == 'scenes[2].stems[1].path', d
    if expected_reason:
        assert d['args']['reason'] == expected_reason, d
    assert rejected['outputs'] == [] and not d['args']['publication']['payload_published']
    if label == 'reject-high-rate-native-facts':
        assert d['args']['media'] == {'sample_rate_hz': 96000, 'channels': 1, 'source_frames': 384000}
    selected.write_bytes(original)
assert inventory(root / 'inputs') == original_inventory
# This known period-4 rejection vector reaches the actual encoded-media quality
# gate. Retain its measured report and native source identity, not a guessed one.
selected.write_bytes(original[:44] + struct.pack('<hhhh', 24576, 24576, -24576, -24576) * 96000)
run('reject-real-quality-gate-exact-slot', ['--diagnostics-json', 'reports/quality-gate.json', 'check-scene', 'inputs/recipe.json'], 3)
quality_failure = json.loads((root / 'reports/quality-gate.json').read_bytes())['diagnostics'][0]
assert quality_failure['args']['field'] == 'scenes[2].stems[1].path'
assert quality_failure['args']['reason'] == 'AudioQualityGateFailed'
quality_compiler = quality_failure['args']['compiler']
assert quality_compiler['stage'] == 'media' and isinstance(quality_compiler['sound_id'], str)
quality_report = quality_compiler['failed_quality_report']
assert quality_report['verdict'] == 'fail' and quality_report['failures'] != 0
assert quality_report['stage'] == 'decoded_encoded'
assert quality_report['frames'] == 384000 and quality_report['channels'] == 1
selected.write_bytes(original)
assert inventory(root / 'inputs') == original_inventory
# This real full-scale PCM16 test vector fails later codec processing with
# SampleOutOfRange, before a quality report or source identity is available.
# Retain the actual cause globally; do not invent a stem or quality verdict.
selected.write_bytes(original[:44] + struct.pack('<h', 32767) * 384000)
run('reject-global-codec-range', ['--diagnostics-json', 'reports/codec-range.json', 'check-scene', 'inputs/recipe.json'], 3)
codec_failure = json.loads((root / 'reports/codec-range.json').read_bytes())['diagnostics'][0]
assert codec_failure['args']['field'] == 'project'
assert codec_failure['args']['reason'] == 'SampleOutOfRange'
assert codec_failure['args']['compiler']['stage'] == 'media'
assert codec_failure['args']['compiler']['sound_id'] is None
assert codec_failure['args']['compiler']['failed_quality_report'] is None
selected.write_bytes(original)
assert inventory(root / 'inputs') == original_inventory
# Global recipe errors retain global fields instead of blaming a stem.
bad_recipe = dict(recipe, generation=0)
(root / 'inputs/recipe.json').write_text(json.dumps(bad_recipe))
run('reject-global-generation', ['--diagnostics-json', 'reports/global.json', 'check-scene', 'inputs/recipe.json'], 3)
global_failure = json.loads((root / 'reports/global.json').read_bytes())['diagnostics'][0]
assert global_failure['args']['field'] == 'generation'
assert global_failure['args']['reason'] == 'positive_generation_required'
(root / 'inputs/recipe.json').write_bytes(recipe_bytes)
assert inventory(root / 'inputs') == original_inventory
no_publication()
summary = {'schema': 'bugu.sme.stem-preflight-smoke/v1', 'status': 'pass', 'checks': checks, 'input_file_count': len(original_inventory), 'inputs_unchanged': True, 'project_published': False, 'runtime_executed': False, 'binary_sha256': sha(binary.read_bytes())}
(root / 'logs/summary.json').write_text(json.dumps(summary, indent=2) + '\n')
print(json.dumps(summary, indent=2))
