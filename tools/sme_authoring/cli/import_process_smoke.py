#!/usr/bin/env python3
"""Only new arranged-slot import consumers of the actual registered executable.

No historical robustness root or prior passing process suite is rerun here.
Fixtures are original source declarations and an existing CC0 WAV; output banks
are produced only by the public CLI and inspected only through its normal API.
"""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib

binary = Path(sys.argv[1]).resolve(strict=True)
repo = Path(__file__).resolve().parents[3]
source = (repo / 'tests/fixtures/sme/authoring-pipeline/project.toml').read_bytes()
wav = (repo / 'tests/fixtures/sme/media-pipeline/src44100.wav').read_bytes()
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


with tempfile.TemporaryDirectory(prefix='sme-author-import-') as name:
    root = Path(name)
    (root / 'template/audio').mkdir(parents=True)
    (root / 'template/markers').mkdir()
    (root / 'template/project.toml').write_bytes(source)
    (root / 'incoming.wav').write_bytes(wav)

    def run(label, argv, expected=0, stdout=None):
        result = subprocess.run([str(binary), *argv], cwd=root,
                                stdout=subprocess.PIPE if stdout is None else stdout,
                                stderr=subprocess.PIPE, timeout=60)
        assert result.returncode == expected, (label, result.returncode,
                                               result.stderr.decode('utf-8', 'replace'))
        checks.append(label)
        return result

    def arguments(destination, template='template', incoming='incoming.wav', sound='stem'):
        return ['import', template, '--into', destination, '--asset', sound, incoming, 'audio/captured.wav']

    def report(path):
        return json.loads((root / path).read_bytes())

    def absent(path):
        assert not os.path.lexists(root / path), path

    first = json.loads(run('missing arranged slot imports original bytes into fresh project',
                           ['--diagnostics-json', 'import.json', *arguments('imported')]).stdout)
    assert first['scope'] == 'media' and first['media_validated'] and not first['bank_validated']
    assert (root / 'imported/audio/captured.wav').read_bytes() == wav
    canonical = (root / 'imported/project.toml').read_bytes()
    declared = tomllib.loads(canonical.decode())['sounds'][0]['source_import']
    assert declared['version'] == 1 and declared['source_hash'] == sha(wav)
    assert declared['source_rate_hz'] == 44100 and declared['source_layout'] == 'mono'
    assert declared['source_channel_mask'] == 4
    assert (root / 'template/project.toml').read_bytes() == source
    absent('template/audio/private-recording.wav')
    assert b'private production note' in canonical
    diagnostic = report('import.json')
    assert diagnostic['success'] and diagnostic['diagnostics'][0]['code'] == 'author.ProjectImported'
    assert len(diagnostic['outputs']) == 2 and diagnostic['outputs'][0]['hash'] == sha(canonical)
    assert diagnostic['diagnostics'][0]['args']['published_assets'] == 1
    assert diagnostic['diagnostics'][0]['args']['publication'] == dict(container_retained=True, container_location='unverified', container_mode_at_acquisition=0o700, payload_published=True, payload_cleanup='not_needed')
    for data in (first, diagnostic):
        public = json.dumps(data)
        assert str(root) not in public and 'incoming.wav' not in public and 'private production note' not in public
    checks.append('original identity, author metadata preservation and public report privacy')
    second = json.loads(run('repeated capture produces deterministic canonical source and report', arguments('repeated')).stdout)
    assert (root / 'repeated/project.toml').read_bytes() == canonical and first == second
    rebuilt = json.loads(run('imported source passes the real full build gate', ['build', 'imported', '--output', 'one.smebank']).stdout)
    run('second imported source produces identical bank bytes', ['build', 'repeated', '--output', 'two.smebank'])
    assert (root / 'one.smebank').read_bytes() == (root / 'two.smebank').read_bytes()
    assert rebuilt['artifact_sha256'] == sha((root / 'one.smebank').read_bytes())
    inspected = json.loads(run('normal inspection consumes genuinely produced imported bank', ['inspect', 'one.smebank']).stdout)
    assert inspected['artifact_sha256'] == rebuilt['artifact_sha256']
    run('existing project directory is never replaced', arguments('imported'), 4)
    assert (root / 'imported/project.toml').read_bytes() == canonical
    (root / 'occupied').write_bytes(b'preserve existing file')
    run('existing project file is never replaced', arguments('occupied'), 4)
    assert (root / 'occupied').read_bytes() == b'preserve existing file'
    run('missing destination parent fails before publication', arguments('missing/fresh'), 4)
    absent('missing')
    run('source audio namespace is protected', arguments('template/audio/fresh'), 4)
    absent('template/audio/fresh')
    run('diagnostic cannot enter fresh destination namespace', ['--diagnostics-json', 'fresh/report.json', *arguments('fresh')], 4)
    absent('fresh')
    (root / 'incoming.json').write_bytes(wav)
    run('diagnostic cannot alias incoming source bytes', ['--diagnostics-json', 'incoming.json', *arguments('fresh', incoming='incoming.json')], 4)
    assert (root / 'incoming.json').read_bytes() == wav
    absent('fresh')
    run('existing diagnostic prevents transaction', ['--diagnostics-json', 'import.json', *arguments('fresh')], 4)
    absent('fresh')
    run('duplicate sound selections are rejected before publication', [*arguments('fresh'), '--asset', 'stem', 'incoming.wav', 'audio/second.wav'], 3)
    absent('fresh')
    run('destination traversal is rejected as usage', ['import', 'template', '--into', 'fresh', '--asset', 'stem', 'incoming.wav', 'audio/../escape.wav'], 2)
    run('analysis and mutation modes cannot mix', [*arguments('fresh'), '--analyze-only'], 2)
    run('incomplete import requires both destination and assets', ['import', 'template', '--into', 'fresh'], 2)
    absent('fresh')
    run('into option owns its invalid option-shaped value', ['--diagnostics-json', 'owned-into.json', 'import', 'template', '--into', '--diagnostics-json', '--asset', 'stem', 'incoming.wav', 'audio/copied.wav'], 2)
    assert report('owned-into.json')['diagnostics'][0]['args']['reason'] == 'unsafe'
    run('asset source option owns its invalid option-shaped value', ['--diagnostics-json', 'owned-asset.json', *arguments('fresh', incoming='--diagnostics-json')], 2)
    assert report('owned-asset.json')['diagnostics'][0]['args']['reason'] == 'unsafe'
    renamed = source.replace(b'"stem"', b'"--diagnostics-json"')
    (root / 'template/project.toml').write_bytes(renamed)
    run('option-shaped sound identity has actual shared-parser ownership', ['--diagnostics-json', 'owned-id.json', *arguments('owned-id', sound='--diagnostics-json')])
    assert report('owned-id.json')['success']
    run('actual duplicate diagnostic after owned ID is mutation-free', ['--diagnostics-json', 'duplicate.json', *arguments('fresh', sound='--diagnostics-json'), '--diagnostics-json', 'other.json'], 2)
    absent('duplicate.json')
    absent('other.json')
    absent('fresh')
    (root / 'template/project.toml').write_bytes(source)
    run('new source skeleton remains available', ['new', 'unarranged'])
    run('unarranged import retains official storage assignment failure', ['--diagnostics-json', 'unarranged.json', *arguments('fresh', template='unarranged')], 3)
    assert report('unarranged.json')['diagnostics'][0]['code'] == 'pipeline.InvalidStorageDecision'
    absent('fresh')
    modified = bytearray(wav)
    modified[-1] ^= 1
    (root / 'imported/audio/captured.wav').write_bytes(modified)
    run('build authenticates persisted original source bytes', ['--diagnostics-json', 'identity.json', 'build', 'imported', '--output', 'changed.smebank'], 3)
    identity = report('identity.json')['diagnostics'][0]
    assert identity['code'] == 'pipeline.SourceExpectationMismatch'
    assert identity['field'] == 'source_import.source_hash' and identity['args']['stage'] == 'media'
    absent('changed.smebank')
    (root / 'imported/audio/captured.wav').write_bytes(wav)
    assert b'version = 1' in canonical
    (root / 'imported/project.toml').write_bytes(canonical.replace(b'version = 1', b'version = 2'))
    run('unknown source import extension fails in existing parser', ['--diagnostics-json', 'version.json', 'validate', 'imported', '--source-only'], 3)
    assert report('version.json')['diagnostics'][0]['code'] == 'source.UnsupportedSourceImportVersion'
    (root / 'imported/project.toml').write_bytes(canonical)
    if os.name == 'posix':
        (root / 'linked.wav').symlink_to('incoming.wav')
        run('incoming symlink cannot be captured', arguments('fresh', incoming='linked.wav'), 4)
        absent('fresh')
        (root / 'linked-parent').symlink_to('template', target_is_directory=True)
        run('destination parent symlink cannot be followed', arguments('linked-parent/fresh'), 4)
        absent('template/fresh')
        (root / 'linked-leaf').symlink_to('occupied')
        run('existing destination symlink cannot be replaced', arguments('linked-leaf'), 4)
        assert (root / 'linked-leaf').is_symlink()
        os.mkfifo(root / 'incoming.fifo')
        run('incoming FIFO cannot block capture', arguments('fresh', incoming='incoming.fifo'), 4)
        absent('fresh')
    if Path('/dev/full').exists():
        with open('/dev/full', 'wb') as sink:
            run('required stdout failure prevents fresh project publication', ['--diagnostics-json', 'stdout.json', *arguments('fresh')], 4, stdout=sink)
        absent('fresh')
        assert not report('stdout.json')['success'] and not report('stdout.json')['outputs']
    retained = list(root.glob('.sme-import-*'))
    assert retained and all(path.is_dir() and not list(path.iterdir()) for path in retained)
    assert all(path.stat().st_mode & 0o077 == 0 for path in retained)
    checks.append('ordinary paths retain only reported private empty staging containers')

print(json.dumps({'count': len(checks), 'checks': checks,
                  'executable_sha256': sha(binary.read_bytes())}, indent=2))
