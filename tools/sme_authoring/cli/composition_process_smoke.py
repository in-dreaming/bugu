#!/usr/bin/env python3
"""New integrated real CLI consumer. Explicit authored source edits use source/v1.

The CLI owns all import/build/preview products. This script writes an explicit
arrangement through the normal source-text interface; it never builds bank,
media, replay or schedule bytes. No old robustness or process root is selected.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import wave

binary = Path(sys.argv[1]).resolve(strict=True)
repo = Path(__file__).resolve().parents[3]
wav = (repo / 'tests/fixtures/sme/media-pipeline/src44100.wav').read_bytes()
arrangement = (repo / 'tests/fixtures/sme/authoring-composition/arrangement.toml').read_text()
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix='sme-author-composition-') as name:
    root = Path(name)

    def run(label, argv, expected=0):
        result = subprocess.run([str(binary), *argv], cwd=root, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, timeout=120)
        assert result.returncode == expected, (label, result.returncode, result.stderr.decode('utf-8', 'replace'))
        checks.append(label)
        return result

    def report(path):
        return json.loads((root / path).read_bytes())

    def absent(path):
        assert not os.path.lexists(root / path), path

    import_args = ['import', 'template', '--pre-arrangement', '--into', 'imported',
                   '--asset', 'stem', 'incoming.wav', 'audio/original.wav']
    preview_args = ['preview', 'imported', '--into', 'previewed', '--frames', '2048']
    run('new creates the real source skeleton', ['new', 'template', '--initial-state', 'idle', '--profile', 'analysis'])
    original = (root / 'template/project.toml').read_bytes()
    (root / 'incoming.wav').write_bytes(wav)
    preliminary = json.loads(run('pre-arrangement imports original source before arrangement',
                                 ['--diagnostics-json', 'import.json', *import_args]).stdout)
    source = (root / 'imported/project.toml').read_bytes()
    declaration = tomllib.loads(source.decode())['sounds'][0]['source_import']
    assert declaration['source_hash'] == sha(wav)
    assert declaration['source_rate_hz'] == 44100 and declaration['version'] == 1
    assert preliminary['canonical_source_sha256'] == sha(source)
    assert preliminary['scope'] == 'pre_arrangement' and preliminary['normalized_source_quality_checked']
    for key in ('segment_alignment_checked', 'segment_loop_quality_checked', 'storage_decided',
                'encoded_media_checked', 'domain_validated', 'bank_validated', 'runtime_previewed'):
        assert preliminary[key] is False, key
    assert report('import.json')['diagnostics'][0]['args']['publication']['payload_published']
    checks.append('original source identity and preliminary-only qualification are truthful')
    run('unarranged source validation remains source-only', ['validate', 'imported', '--source-only'])
    run('unarranged real media gate still rejects missing storage assignment', ['import', 'imported', '--analyze-only'], 3)
    run('unarranged build preserves its required producer gate', ['build', 'imported', '--output', 'unarranged.smebank'], 5)
    absent('unarranged.smebank')

    # An explicit author edit. Original source_import bytes stay intact. This is
    # the existing supported text-edit API, not an inferred arrangement command.
    text = source.decode()
    state = '[[states]]\nid = "idle"\n'
    profile = '[[platforms]]\nid = "analysis"\n'
    assert text.count(state) == text.count(profile) == 1
    text = text.replace(state, state + 'theme = "theme"\nselector = "fixed"\n')
    text = text.replace(profile, profile + 'resident_limit_bytes = 9600\nprofile_hash = "' + '17' * 32 + '"\n')
    text = 'required_capabilities = ["core", "tempo", "selection", "bus", "multichannel"]\n' + text + '\n' + arrangement
    (root / 'imported/project.toml').write_text(text)
    assert tomllib.loads(text)['sounds'][0]['source_import'] == declaration
    assert tomllib.loads(text)['generation'] == tomllib.loads(source.decode())['generation']
    run('explicit arrangement edit is accepted by the sole source parser', ['validate', 'imported', '--source-only'])
    validated = json.loads(run('arranged validate runs the full real build gate', ['validate', 'imported']).stdout)
    assert validated['scope'] == 'compiled'
    first = json.loads(run('arranged build emits the actual bank', ['build', 'imported', '--output', 'one.smebank']).stdout)
    second = json.loads(run('repeated composed build is deterministic', ['build', 'imported', '--output', 'two.smebank']).stdout)
    assert first == second
    bank = (root / 'one.smebank').read_bytes()
    assert bank == (root / 'two.smebank').read_bytes()
    assert first['artifact_sha256'] == sha(bank)
    inspected = json.loads(run('normal inspect reads the composed bank', ['inspect', 'one.smebank']).stdout)
    assert inspected['artifact_sha256'] == first['artifact_sha256']
    assert inspected['bank_content_hash'] == first['bank_content_hash']
    preview = json.loads(run('real compatibility preview and complete fresh-owner replay consume the same source',
                             ['--diagnostics-json', 'preview.json', *preview_args]).stdout)
    assert preview == report('previewed/manifest.json')
    assert preview['runtime_mode'] == 'compatibility_resident_stereo'
    assert preview['complete_recording'] and preview['fresh_owner_replay_verified']
    assert preview['compiled_artifact_sha256'] == first['artifact_sha256']
    assert preview['canonical_source_sha256'] == first['canonical_source_sha256']
    assert (root / 'previewed/bank.smebank').read_bytes() == bank
    expected = {'bank.smebank', 'preview.wav', 'inputs.smerpl', 'schedule.smesch', 'manifest.json'}
    assert {p.name for p in (root / 'previewed').iterdir()} == expected
    for file, field in {'preview.wav': 'wav_sha256', 'inputs.smerpl': 'replay_input_sha256', 'schedule.smesch': 'canonical_schedule_sha256'}.items():
        assert sha((root / 'previewed' / file).read_bytes()) == preview[field]
    with wave.open(io.BytesIO((root / 'previewed/preview.wav').read_bytes())) as rendered:
        assert (rendered.getnchannels(), rendered.getframerate(), rendered.getsampwidth(), rendered.getnframes()) == (2, 48000, 2, 2048)
        assert any(rendered.readframes(2048))
    assert preview['original_shutdown'] == preview['replay_shutdown'] == {'sample_leases': 0, 'live_instances': 0}
    checks.append('five real files carry separate hashes, nonzero PCM and actual zero-owner shutdown reports')
    run('arranged import uses the shared publisher with the stronger media gate',
        ['import', 'imported', '--into', 'arranged-copy', '--asset', 'stem', 'incoming.wav', 'audio/original.wav'])
    run('arranged copy rebuilds identically', ['build', 'arranged-copy', '--output', 'copy.smebank'])
    assert (root / 'copy.smebank').read_bytes() == bank
    assert (root / 'template/project.toml').read_bytes() == original
    assert (root / 'imported/audio/original.wav').read_bytes() == wav
    checks.append('preliminary and arranged imports preserve original bytes and the original template')
    run('preview beyond the finite authored tempo map fails without publication',
        ['--diagnostics-json', 'overrange.json', 'preview', 'imported', '--into', 'overrange', '--frames', '4096'], 3)
    failure = report('overrange.json')['diagnostics'][0]
    assert failure['code'] == 'preview.InvalidTempo' and failure['args']['stage'] == 'render'
    assert not failure['args']['cleanup_pending']
    absent('overrange')
    run('existing import is not clobbered', import_args, 4)
    run('existing preview is not clobbered', preview_args, 4)
    for command, options in [('import', ['--into', 'fresh', '--asset', '--diagnostics-json', 'incoming.wav', 'audio/original.wav']),
                             ('preview', ['--into', 'fresh', '--frames', '256', '--state-at', '0', '--diagnostics-json'])]:
        run(command + ' actual duplicate reports retain ownership of option values',
            ['--diagnostics-json', 'duplicate.json', command, 'imported', *options, '--diagnostics-json', 'other.json'], 2)
    absent('duplicate.json')
    absent('other.json')
    absent('fresh')
    # Mutation is deliberately after all valid products have been checked.
    (root / 'imported/audio/original.wav').write_bytes(b'changed original recording')
    for label, args in [('build', ['build', 'imported', '--output', 'bad.smebank']),
                        ('preview', ['preview', 'imported', '--into', 'bad-preview', '--frames', '2048'])]:
        run(label + ' rejects changed captured originals before publication', ['--diagnostics-json', label + '-bad.json', *args], 3)
        failure = report(label + '-bad.json')['diagnostics'][0]
        assert failure['code'] == 'pipeline.SourceExpectationMismatch'
        assert failure['field'] == 'source_import.source_hash' and failure['args']['stage'] == 'media'
    absent('bad.smebank')
    absent('bad-preview')
    for value in (preliminary, first, preview, report('import.json'), report('preview.json')):
        public = json.dumps(value)
        assert str(root) not in public and 'incoming.wav' not in public and 'audio/original.wav' not in public
    checks.append('composed reports remain free of original asset and host paths')
    for container in root.glob('.sme-import-*'):
        assert (container.stat().st_mode & 0o777) == 0o700 and not list(container.iterdir())
    checks.append('shared publisher retains only empty restrictive containers under its documented trust boundary')

print(json.dumps(dict(count=len(checks), checks=checks, executable_sha256=sha(binary.read_bytes())), indent=2))
