#!/usr/bin/env python3
"""Real executable tests for the new authoring consumer, not bank robustness QA."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

binary = Path(sys.argv[1]).resolve(strict=True)
repo = Path(__file__).resolve().parents[3]
base = subprocess.run([sys.executable, str(Path(__file__).with_name('process_smoke.py')), str(binary)], capture_output=True, check=True, timeout=120)
checks = ['source CLI: ' + item for item in json.loads(base.stdout)['checks']]
source = (repo / 'tests/fixtures/sme/authoring-pipeline/project.toml').read_bytes()
wav = (repo / 'tests/fixtures/sme/media-pipeline/src44100.wav').read_bytes()

def sha(data):
    return hashlib.sha256(data).hexdigest()

with tempfile.TemporaryDirectory(prefix='sme-author-media-') as name:
    root = Path(name)
    (root / 'score/audio').mkdir(parents=True)
    (root / 'score/markers').mkdir()
    (root / 'score/project.toml').write_bytes(source)
    (root / 'score/audio/private-recording.wav').write_bytes(wav)

    def run(label, argv, expected=0, stdout=None):
        result = subprocess.run([str(binary), *argv], cwd=root, stdout=subprocess.PIPE if stdout is None else stdout, stderr=subprocess.PIPE, timeout=60)
        assert result.returncode == expected, (label, result.returncode, result.stderr.decode('utf-8', 'replace'))
        checks.append(label)
        return result

    analysis = json.loads(run('actual declared media analysis', ['import', 'score', '--analyze-only']).stdout)
    assert analysis['scope'] == 'media' and not analysis['bank_validated'] and analysis['bank_content_hash'] is None
    assert analysis['sounds'][0]['import']['source_sample_rate'] == 44100
    assert analysis['sounds'][0]['import']['target_sample_rate'] == 48000
    validated = json.loads(run('actual shared complete project gate', ['validate', 'score']).stdout)
    assert validated['bank_validated'] and not validated['runtime_previewed']
    assert not list(root.glob('*.smebank'))
    built = json.loads(run('actual explicit bank publication', ['--diagnostics-json', 'build.json', 'build', 'score', '--output', 'one.smebank']).stdout)
    data = (root / 'one.smebank').read_bytes()
    assert sha(data) == built['artifact_sha256']
    assert data[64:96].hex() == built['bank_content_hash']
    diagnostic = json.loads((root / 'build.json').read_bytes())
    assert diagnostic['success'] and diagnostic['outputs'] == [{'kind': 'compiled_bank', 'file': None, 'hash': sha(data)}]
    second = json.loads(run('deterministic fresh repeated build', ['build', 'score', '--output', 'two.smebank']).stdout)
    assert data == (root / 'two.smebank').read_bytes() and built == second
    inspected = json.loads(run('ordinary compiled bank inspection', ['inspect', 'one.smebank']).stdout)
    assert inspected['scope'] == 'inspected' and inspected['bank_validated']
    assert inspected['canonical_source_sha256'] is None and inspected['storage_decisions'] is None
    assert inspected['artifact_sha256'] == built['artifact_sha256']
    assert not inspected['media_validated'] and inspected['stored_media_provenance_checked']
    for public in [analysis, validated, built, inspected]:
        encoded = json.dumps(public)
        assert str(root) not in encoded and 'private-recording' not in encoded and 'private production note' not in encoded
    checks.append('source privacy and hash scopes')
    (root / 'score/project.toml').write_bytes(source.replace(b'private production note', b'changed private note'))
    changed = json.loads(run('author metadata changes source hash only', ['build', 'score', '--output', 'three.smebank']).stdout)
    assert changed['canonical_source_sha256'] != built['canonical_source_sha256']
    assert (root / 'three.smebank').read_bytes() == data
    (root / 'score/project.toml').write_bytes(source)
    run('existing bank cannot be clobbered', ['build', 'score', '--output', 'one.smebank'], 4)
    assert (root / 'one.smebank').read_bytes() == data
    run('output option owns invalid option-shaped path', ['--diagnostics-json', 'owned-output.json', 'build', 'score', '--output', '--diagnostics-json'], 2)
    invalid_output = json.loads((root / 'owned-output.json').read_bytes())
    assert invalid_output['diagnostics'][0]['args']['reason'] == 'unsafe'
    run('real duplicate report after owned output value', ['--diagnostics-json', 'duplicate-output.json', 'build', 'score', '--output', '--diagnostics-json', '--diagnostics-json', 'other.json'], 2)
    assert not (root / 'duplicate-output.json').exists() and not (root / 'other.json').exists()
    run('bank path traversal', ['build', 'score', '--output', '../escape.smebank'], 2)
    run('bank source namespace', ['build', 'score', '--output', 'score/audio/blocked.smebank'], 4)
    run('report source namespace', ['--diagnostics-json', 'score/audio/blocked.json', 'build', 'score', '--output', 'blocked.smebank'], 4)
    assert not (root / 'blocked.smebank').exists() and not (root / 'score/audio/blocked.json').exists()
    run('existing report blocks bank', ['--diagnostics-json', 'build.json', 'build', 'score', '--output', 'blocked.smebank'], 4)
    assert not (root / 'blocked.smebank').exists()
    run('missing bank output parent', ['build', 'score', '--output', 'missing/out.smebank'], 4)
    run('missing inspect input', ['inspect', 'missing.smebank'], 4)
    run('bare import still unavailable', ['import', 'score'], 5)
    run('runtime preview still unavailable', ['preview', 'score'], 5)
    run('unknown version retains parser error', ['migrate', 'score', '--to', 'source/v0'], 2)
    run('empty source skeleton', ['new', 'empty'])
    run('missing producer is exact nonzero failure', ['--diagnostics-json', 'missing-pass.json', 'build', 'empty', '--output', 'no-pass.smebank'], 5)
    missing = json.loads((root / 'missing-pass.json').read_bytes())
    assert missing['diagnostics'][0]['code'] == 'pipeline.MissingRequiredPass' and not missing['outputs']
    assert not (root / 'no-pass.smebank').exists()
    # Ordinary authored storage change invokes real encoder/indexer, never a
    # patched bank or malformed-bank audit.
    (root / 'score/project.toml').write_bytes(source.replace(b'resident_limit_bytes=9600', b'resident_limit_bytes=9596').replace(b'"bus","multichannel"', b'"bus","streaming","multichannel"'))
    streamed = json.loads(run('actual forced streaming production', ['build', 'score', '--output', 'stream.smebank']).stdout)
    assert streamed['storage_decisions'][0]['forced_streaming']
    assert streamed['sounds'][0]['codec']['kind'] == 'ogg_opus'
    assert streamed['sounds'][0]['seek_entry_count'] > 0
    assert streamed['sounds'][0]['encoded_quality']['stage'] == 'decoded_encoded'
    run('ordinary produced streaming inspection', ['inspect', 'stream.smebank'])
    (root / 'score/project.toml').write_bytes(source)
    if os.name == 'posix':
        (root / 'linked').symlink_to('score', target_is_directory=True)
        run('bank parent symlink', ['build', 'score', '--output', 'linked/out.smebank'], 4)
        (root / 'linked.smebank').symlink_to('one.smebank')
        run('bank leaf symlink', ['build', 'score', '--output', 'linked.smebank'], 4)
        run('inspect leaf symlink', ['inspect', 'linked.smebank'], 4)
        os.mkfifo(root / 'fifo.smebank')
        run('inspect FIFO cannot block', ['inspect', 'fifo.smebank'], 4)
    if Path('/dev/full').exists():
        with open('/dev/full', 'wb') as sink:
            run('actual stdout failure prevents bank publication', ['--diagnostics-json', 'stdout.json', 'build', 'score', '--output', 'stdout.smebank'], 4, stdout=sink)
        assert not (root / 'stdout.smebank').exists()
        assert not json.loads((root / 'stdout.json').read_bytes())['success']

print(json.dumps({'count': len(checks), 'checks': checks, 'executable_sha256': sha(binary.read_bytes())}, indent=2))
