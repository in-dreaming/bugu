#!/usr/bin/env python3
"""Genuine new explicit pre-arrangement CLI consumers; no legacy review roots."""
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
wav = (repo / 'tests/fixtures/sme/media-pipeline/src44100.wav').read_bytes()
checks = []


def sha(data):
    return hashlib.sha256(data).hexdigest()


def preliminary(report):
    assert report['scope'] == 'pre_arrangement'
    assert report['normalized_source_quality_checked']
    for key in ('segment_alignment_checked', 'segment_loop_quality_checked', 'storage_decided',
                'encoded_media_checked', 'domain_validated', 'bank_validated', 'runtime_previewed'):
        assert report[key] is False, key


with tempfile.TemporaryDirectory(prefix='sme-author-prearrangement-') as name:
    root = Path(name)

    def run(label, argv, expected=0, stdout=None):
        result = subprocess.run([str(binary), *argv], cwd=root,
                                stdout=subprocess.PIPE if stdout is None else stdout,
                                stderr=subprocess.PIPE, timeout=60)
        assert result.returncode == expected, (label, result.returncode,
                                               result.stderr.decode('utf-8', 'replace'))
        checks.append(label)
        return result

    def arguments(destination, template='template', incoming='incoming.wav', sound='stem'):
        return ['import', template, '--pre-arrangement', '--into', destination,
                '--asset', sound, incoming, 'audio/original.wav']

    def absent(path):
        assert not os.path.lexists(root / path), path

    run('real new command creates an unarranged source template', ['new', 'template'])
    template = (root / 'template/project.toml').read_bytes()
    (root / 'incoming.wav').write_bytes(wav)
    first = json.loads(run('explicit preliminary import succeeds before arrangement',
                           ['--diagnostics-json', 'first.json', *arguments('imported')]).stdout)
    preliminary(first)
    facts = first['sources'][0]['analysis']
    preliminary(facts)
    assert facts['loop_basis'] == 'absent' and facts['normalized_quality']['loop'] is None
    assert facts['source_import']['source_rate_hz'] == 44100
    assert facts['source_import']['target_rate_hz'] == 48000
    canonical = (root / 'imported/project.toml').read_bytes()
    source = tomllib.loads(canonical.decode())
    assert not source.get('segments')
    declaration = source['sounds'][0]['source_import']
    assert declaration['version'] == 1 and declaration['source_hash'] == sha(wav)
    assert declaration['source_rate_hz'] == 44100 and declaration['source_layout'] == 'mono'
    assert (root / 'imported/audio/original.wav').read_bytes() == wav
    assert (root / 'template/project.toml').read_bytes() == template
    assert first['canonical_source_sha256'] == sha(canonical)
    diagnostic = json.loads((root / 'first.json').read_bytes())
    assert diagnostic['success'] and diagnostic['diagnostics'][0]['code'] == 'author.SourceAssetsImported'
    details = diagnostic['diagnostics'][0]['args']
    preliminary(details)
    assert details['selected_assets'] == details['published_assets'] == 1
    assert details['publication'] == dict(container_retained=True, container_location='unverified',
                                        container_mode_at_acquisition=0o700, payload_published=True,
                                        payload_cleanup='not_needed')
    assert diagnostic['outputs'][0]['hash'] == sha(canonical)
    public = json.dumps([first, diagnostic])
    assert str(root) not in public and 'incoming.wav' not in public and 'audio/original.wav' not in public
    checks.append('actual original identity, source-stage flags, publication status and report privacy')
    second = json.loads(run('preliminary capture is deterministic', arguments('repeated')).stdout)
    assert first == second and (root / 'repeated/project.toml').read_bytes() == canonical
    run('canonical imported source passes only source validation', ['validate', 'imported', '--source-only'])
    run('unchanged full media path rejects unarranged sounds', ['import', 'imported', '--analyze-only'], 3)
    # The default new template retains required producer declarations; full build
    # may fail MissingRequiredPass before the media storage gate is reached.
    run('ordinary build still fails closed at its required producer gate',
        ['build', 'imported', '--output', 'unarranged.smebank'], 5)
    absent('unarranged.smebank')
    run('existing destination is never replaced', arguments('imported'), 4)
    assert (root / 'imported/project.toml').read_bytes() == canonical
    run('diagnostic cannot enter fresh destination', ['--diagnostics-json', 'fresh/report.json', *arguments('fresh')], 4)
    absent('fresh')
    (root / 'incoming.json').write_bytes(wav)
    run('diagnostic cannot alias original input', ['--diagnostics-json', 'incoming.json', *arguments('fresh', incoming='incoming.json')], 4)
    assert (root / 'incoming.json').read_bytes() == wav
    absent('fresh')
    run('project source namespace is protected', arguments('template/audio/fresh'), 4)
    absent('template/audio/fresh')
    run('mixed read-only and preliminary modes are rejected', [*arguments('fresh'), '--analyze-only'], 2)
    run('preliminary flag requires a fresh ingestion target', ['import', 'template', '--pre-arrangement'], 2)
    run('duplicate preliminary flag is rejected', [*arguments('fresh'), '--pre-arrangement'], 2)
    run('genuine duplicate diagnostic is rejected without mutation',
        ['--diagnostics-json', 'duplicate.json', *arguments('fresh', sound='--diagnostics-json'),
         '--diagnostics-json', 'other.json'], 2)
    absent('duplicate.json')
    absent('fresh')
    run('literal option-shaped source ID retains token ownership',
        ['--diagnostics-json', 'option.json', *arguments('option-id', sound='--diagnostics-json')])
    assert tomllib.loads((root / 'option-id/project.toml').read_text())['sounds'][0]['id'] == '--diagnostics-json'
    (root / 'linked.wav').symlink_to('incoming.wav')
    run('symlink original input is rejected', arguments('fresh', incoming='linked.wav'), 4)
    absent('fresh')
    (root / 'template-link').symlink_to('template', target_is_directory=True)
    run('symlink destination parent is rejected', arguments('template-link/fresh'), 4)
    absent('template/fresh')
    (root / 'imported/audio/original.wav').write_bytes(b'changed original bytes')
    changed = run('unchanged referenced source must authenticate original bytes',
                  ['--diagnostics-json', 'changed.json', 'import', 'imported', '--pre-arrangement',
                   '--into', 'fresh', '--asset', 'other', 'incoming.wav', 'audio/other.wav'], 3)
    error = json.loads((root / 'changed.json').read_bytes())['diagnostics'][0]
    assert error['code'] == 'pipeline.SourceExpectationMismatch'
    assert error['field'] == 'source_import.source_hash'
    absent('fresh')
    if Path('/dev/full').exists():
        with open('/dev/full', 'wb') as full:
            run('required stdout failure prevents publication', arguments('fresh'), 4, stdout=full)
        absent('fresh')
    for container in root.glob('.sme-import-*'):
        assert (container.stat().st_mode & 0o777) == 0o700
        assert not list(container.iterdir())
    checks.append('completed private containers are empty and restrictive under the documented authority boundary')

print(json.dumps(dict(count=len(checks), checks=checks, executable_sha256=sha(binary.read_bytes())), indent=2))
