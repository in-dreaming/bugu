#!/usr/bin/env python3
"""Only new actual preview executable consumers; no previous process suites.

Compiled banks, recordings and WAV come only from real production CLI calls.
The helper reads identities and ordinary WAV metadata, never implements a bank
or replay decoder. Existing inspect consumes the genuine produced bank.
"""
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

binary = Path(sys.argv[1]).resolve(strict=True)
repo = Path(__file__).resolve().parents[3]
source = (repo / 'tests/fixtures/sme/authoring-pipeline/project.toml').read_bytes()
wav = (repo / 'tests/fixtures/sme/media-pipeline/src44100.wav').read_bytes()
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix='sme-author-preview-') as name:
    root = Path(name)
    (root / 'score/audio').mkdir(parents=True)
    (root / 'score/markers').mkdir()
    (root / 'score/project.toml').write_bytes(source)
    (root / 'score/audio/private-recording.wav').write_bytes(wav)

    def run(label, argv, expected=0, stdout=None):
        result = subprocess.run([str(binary), *argv], cwd=root,
                                stdout=subprocess.PIPE if stdout is None else stdout,
                                stderr=subprocess.PIPE, timeout=120)
        assert result.returncode == expected, (label, result.returncode,
                                               result.stderr.decode('utf-8', 'replace'))
        checks.append(label)
        return result

    def arguments(destination, *extra, project='score', frames='2048'):
        return ['preview', project, '--into', destination, '--frames', frames, *extra]

    def report(path):
        return json.loads((root / path).read_bytes())

    def absent(path):
        assert not os.path.lexists(root / path), path

    first = json.loads(run('source build to actual public capture and verified replay',
                           ['--diagnostics-json', 'run.json', *arguments('first')]).stdout)
    assert first == report('first/manifest.json')
    assert first['complete_recording'] and first['fresh_owner_replay_verified']
    assert first['runtime_mode'] == 'compatibility_resident_stereo'
    assert first['frame_count'] == 2048 and first['quantum_frames'] == 256
    assert first['original_shutdown'] == first['replay_shutdown'] == {'sample_leases': 0, 'live_instances': 0}
    expected_files = {'bank.smebank', 'preview.wav', 'inputs.smerpl', 'schedule.smesch', 'manifest.json'}
    assert {p.name for p in (root / 'first').iterdir()} == expected_files
    identity_fields = {'bank.smebank': 'compiled_artifact_sha256', 'preview.wav': 'wav_sha256',
                       'inputs.smerpl': 'replay_input_sha256', 'schedule.smesch': 'canonical_schedule_sha256'}
    for file, field in identity_fields.items():
        assert sha((root / 'first' / file).read_bytes()) == first[field]
    with wave.open(io.BytesIO((root / 'first/preview.wav').read_bytes())) as captured:
        assert (captured.getnchannels(), captured.getframerate(), captured.getsampwidth(), captured.getnframes()) == (2, 48000, 2, 2048)
        assert any(captured.readframes(2048))
    checks.append('five actual files, separate identities, PCM16 stereo 48k nonzero samples')
    diagnostic = report('run.json')
    assert diagnostic['success'] and diagnostic['diagnostics'][0]['code'] == 'author.PreviewRendered'
    assert diagnostic['outputs'] == [{'kind': 'preview_bundle', 'file': None,
                                      'hash': sha((root / 'first/manifest.json').read_bytes())}]
    assert diagnostic['diagnostics'][0]['args']['publication'] == dict(container_retained=True, container_location='unverified', container_mode_at_acquisition=0o700, payload_published=True, payload_cleanup='not_needed')
    for value in (first, diagnostic):
        public = json.dumps(value)
        assert str(root) not in public and 'private-recording' not in public and 'private production note' not in public and 'retained_session' not in public
    checks.append('published status, source privacy and pointer-free diagnostic output')
    again = json.loads(run('second actual owner capture is byte deterministic', arguments('second')).stdout)
    assert first == again
    for file in expected_files:
        assert (root / 'first' / file).read_bytes() == (root / 'second' / file).read_bytes()
    inspected = json.loads(run('normal inspect consumes the genuinely produced preview bank', ['inspect', 'first/bank.smebank']).stdout)
    assert inspected['artifact_sha256'] == first['compiled_artifact_sha256']
    assert inspected['bank_content_hash'] == first['bank_content_sha256']
    requested = json.loads(run('actual pause resume emergency-stop inputs and phases', arguments('requested', '--pause-at', '512', '--resume-at', '1024', '--stop-at', '1536')).stdout)
    assert requested['accepted_requests'] == 4 and requested['executed_or_cancelled_phases'] == 4
    assert requested['fresh_owner_replay_verified']
    run('existing group is never clobbered', arguments('first'), 4)
    assert report('first/manifest.json') == first
    (root / 'occupied').write_bytes(b'preserve')
    run('existing file is never replaced', arguments('occupied'), 4)
    assert (root / 'occupied').read_bytes() == b'preserve'
    run('fresh group cannot contain the diagnostic destination', ['--diagnostics-json', 'fresh/report.json', *arguments('fresh')], 4)
    absent('fresh')
    run('input audio namespace is protected', arguments('score/audio/fresh'), 4)
    absent('score/audio/fresh')
    run('input report namespace is protected', ['--diagnostics-json', 'score/audio/report.json', *arguments('fresh')], 4)
    absent('score/audio/report.json')
    absent('fresh')
    run('existing report prevents any new preview artifact', ['--diagnostics-json', 'run.json', *arguments('fresh')], 4)
    absent('fresh')
    run('missing destination parent is explicit IO failure', arguments('missing/fresh'), 4)
    absent('missing')
    for value in ('0', '1', '524544', '+256', 'not-a-frame'):
        run('invalid bounded frame count ' + value, arguments('fresh', frames=value), 2)
        absent('fresh')
    run('request at capture end is rejected', arguments('fresh', '--pause-at', '2048'), 2)
    run('descending request frames are rejected', arguments('fresh', '--pause-at', '1024', '--resume-at', '512'), 2)
    run('unknown state uses parsed source identity lookup', arguments('fresh', '--state-at', '512', 'missing-state'), 2)
    absent('fresh')
    run('into value owns option-shaped token', ['--diagnostics-json', 'owned.json', *arguments('--diagnostics-json')], 2)
    assert report('owned.json')['diagnostics'][0]['args']['reason'] == 'unsafe'
    renamed = source.replace(b'"idle"', b'"--diagnostics-json"')
    (root / 'score/project.toml').write_bytes(renamed)
    run('state option owns core-valid option-shaped identity', ['--diagnostics-json', 'owned-state.json', *arguments('owned-state', '--state-at', '512', '--diagnostics-json')])
    assert report('owned-state.json')['success']
    run('true duplicate report remains mutation-free', ['--diagnostics-json', 'duplicate.json', *arguments('fresh', '--state-at', '512', '--diagnostics-json'), '--diagnostics-json', 'other.json'], 2)
    absent('duplicate.json')
    absent('other.json')
    absent('fresh')
    (root / 'score/project.toml').write_bytes(source)
    run('bare preview stays explicitly unavailable', ['preview', 'score'], 5)
    run('real blank source project creation', ['new', 'empty'])
    run('unchanged full build gate rejects missing producer', ['--diagnostics-json', 'missing-pass.json', *arguments('fresh', project='empty')], 5)
    assert report('missing-pass.json')['diagnostics'][0]['code'] == 'pipeline.MissingRequiredPass'
    absent('fresh')
    altered = source.replace(b'id="master"\nlayout=', b'id="master"\ngain_db=-3\nlayout=')
    assert altered != source
    (root / 'score/project.toml').write_bytes(altered)
    run('genuine compiled unsupported bus semantics fail at public owner', ['--diagnostics-json', 'unsupported.json', *arguments('fresh')], 5)
    assert report('unsupported.json')['diagnostics'][0]['code'] == 'preview.UnsupportedCapability'
    assert report('unsupported.json')['diagnostics'][0]['args']['stage'] == 'create'
    absent('fresh')
    streamed = source.replace(b'resident_limit_bytes=9600', b'resident_limit_bytes=9596').replace(b'"bus","multichannel"', b'"bus","streaming","multichannel"')
    assert streamed != source
    (root / 'score/project.toml').write_bytes(streamed)
    run('real full pipeline streaming output is rejected by bounded preview owner', ['--diagnostics-json', 'streaming.json', *arguments('fresh')], 5)
    assert report('streaming.json')['diagnostics'][0]['code'] == 'preview.UnsupportedCapability'
    absent('fresh')
    (root / 'score/project.toml').write_bytes(source)
    if os.name == 'posix':
        (root / 'linked').symlink_to('score', target_is_directory=True)
        run('symlink destination parent is rejected', arguments('linked/fresh'), 4)
        absent('score/fresh')
        run('symlink destination leaf is rejected', arguments('linked'), 4)
    if Path('/dev/full').exists():
        with open('/dev/full', 'wb') as sink:
            run('actual stdout failure prevents grouped publication', ['--diagnostics-json', 'stdout.json', *arguments('fresh')], 4, stdout=sink)
        absent('fresh')
        assert not report('stdout.json')['success']
    assert (root / 'score/project.toml').read_bytes() == source
    assert (root / 'score/audio/private-recording.wav').read_bytes() == wav
    checks.append('project source and original media remain byte-identical')

linkage = subprocess.check_output(['readelf', '-d', str(binary)], text=True)
assert not any(name in linkage.lower() for name in ('libvulkan', 'libgl.', 'libx11', 'libwayland'))
checks.append('actual ELF dynamic linkage has no GUI GPU dependency')
print(json.dumps({'count': len(checks), 'checks': checks,
                  'executable_sha256': sha(binary.read_bytes())}, indent=2))
