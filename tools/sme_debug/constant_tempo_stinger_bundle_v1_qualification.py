#!/usr/bin/env python3
"""Finite fresh native publisher/consumer/independent PCM qualification.

Usage: python constant_tempo_stinger_bundle_v1_qualification.py CONFIG FRESH_ROOT
CONFIG: {"executables":{"publisher":absolute_path,"consumer":absolute_path,
"oracle":absolute_path,"old_publisher":absolute_path,"old_consumer":absolute_path,
"old_oracle":absolute_path,"creator":absolute_path}, "projects":[{"bpm":120,"project":absolute_directory,
"policy":absolute_json_path,"route":["explore","tension","combat","dialogue","explore"]}, ...]}
Omit projects for self-contained deterministic PCM generation and native create-scene.
Alternatively supply exactly the five independently prepared 120/125/128/144/150 BPM source
projects. They remain untouched. All 15 BPM/sync pairs plus 128/150 fade overlaps
are freshly published, consumed and independently checked. No build or retries.
This harness does not claim Web/editor/device qualification.
"""
import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess
import time

BARS = {120: 96000, 125: 92160, 128: 90000, 144: 80000, 150: 76800}
REJECTIONS = {
    'bpm': 'OverlayTempoMismatch', 'unsupported-bpm': 'UnsupportedOverlayTempo',
    'hash': 'OverlayPayloadMismatch', 'inner-hash': 'OverlayPayloadMismatch',
    'capability': 'UnsupportedOverlayBudget', 'inventory': 'UnexpectedBundleEntry',
    'duplicate': 'DuplicateField', 'bad-json': 'UnexpectedEndOfInput',
    'unsafe-path': 'OverlayPayloadMismatch',
}
OUTPUT = {'output.wav', 'bundle-manifest.json', 'scene-policy.json', 'script.json',
          'preview-provenance.json', 'report.json', 'artifacts.json',
          'envelope.json', 'project.toml', 'overlay.json', 'overlay.wav'}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def persist(path, value):
    path.write_text(json.dumps(value, indent=2) + '\n')


def inventory(root):
    result = {}
    for p in sorted(root.rglob('*')):
        assert not p.is_symlink(), p
        assert p.is_file() or p.is_dir(), p
        if p.is_file():
            result[str(p.relative_to(root))] = sha(p.read_bytes())
    return result


def wav(frames=8192):
    # Deterministic nonzero asymmetric PCM, independent of production fixtures.
    pcm = b''.join(struct.pack('<h', ((i * 97) % 12001) - 6000) for i in range(frames))
    return (b'RIFF' + struct.pack('<I', 36 + len(pcm)) + b'WAVEfmt ' +
            struct.pack('<IHHIIHH', 16, 1, 1, 48000, 96000, 2, 16) +
            b'data' + struct.pack('<I', len(pcm)) + pcm)


def source_with_overlay(source, sync, audio):
    # This is a bounded fixture edit, not a TOML parser or production author API.
    blocks = re.split(r'(?=^\[\[)', source, flags=re.M)
    blocks = [b for b in blocks if not (b.startswith('[[author_metadata]]') and
              re.search(r'^id\s*=\s*[\"\']bugu\.stinger-overlay\.v1[\"\']\s*$', b, re.M))]
    definition = {'schema': 'bugu.sme.stinger-overlay-author/v1',
                  'stinger_id': '00000000000a7101', 'source_path': 'qualification-overlay.wav',
                  'audio_sha256': sha(audio), 'frames': (len(audio) - 44) // 2, 'sync': sync}
    encoded = json.dumps(definition, separators=(',', ':'))
    return ''.join(blocks).rstrip() + '\n\n[[author_metadata]]\nid="bugu.stinger-overlay.v1"\noptional=true\nvalue=' + json.dumps(encoded) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('config', type=Path)
    parser.add_argument('root', type=Path)
    args = parser.parse_args()
    config = json.loads(args.config.read_text())
    root = args.root.resolve()
    root.mkdir(parents=True, exist_ok=False)
    os.umask(0o077)
    executables = {k: Path(v).resolve(strict=True) for k, v in config['executables'].items()}
    assert set(executables) == {'publisher', 'consumer', 'oracle', 'old_publisher', 'old_consumer', 'old_oracle', 'creator'}
    projects = {p['bpm']: p for p in config.get('projects', [])}
    if projects:
        assert set(projects) == set(BARS) and len(config['projects']) == 5
    sources = {bpm: inventory(Path(p['project'])) for bpm, p in projects.items()}
    cases = [(bpm, sync, False) for bpm in BARS for sync in ('immediate', 'next_beat', 'next_bar')]
    cases += [(bpm, 'next_bar', True) for bpm in (128, 150)]
    # Freeze expected schedule before any native execution; default first scene
    # transition is bar 1. Ordinary triggers are after the independently excluded
    # startup region (first steady comparison starts at frame 1408).
    # Early next-bar requests start exactly at the transition boundary and
    # their 8192 overlay frames cover the whole 6000-frame fade. Late immediate
    # submission would correctly fail while a state request is already pending.
    intentions = [{'bpm': bpm, 'sync': sync, 'overlap': overlap,
                   'trigger': 4096 if overlap else 2048}
                  for bpm, sync, overlap in cases]
    freeze = {'schema': 'bugu.sme.constant-tempo-stinger-qualification-freeze/v1',
              'executable_sha256': {k: sha(p.read_bytes()) for k, p in executables.items()},
              'config': config, 'sources': sources, 'intentions': intentions,
              'relocated_bundle_case': '150-next_bar',
              'creator_working_directory': str(root),
              'creator_paths': 'recipe and destination relative to fresh matrix root; all other tool operands unchanged',
              'consumer_negative_errors': REJECTIONS, 'required_negative_exit': 1,
              'legacy_publisher_error': 'UnsupportedConstantTempoOperation',
              'legacy_consumer_error': 'UnknownField',
              'negative_oracle_wrapper_error': 'SceneGraphOracleFailed',
              'negative_oracle_errors': {k: (v if k in ('duplicate', 'bad-json', 'inventory') else 'SceneGraphOracleMismatch') for k, v in REJECTIONS.items()},
              'harness_sha256': sha(Path(__file__).read_bytes()), 'automatic_retries': 0,
              'timeout_seconds_per_process': 240, 'positive_cases': 17,
              'planned_native_invocations': 89 if projects else 94,
              'maximum_native_invocations': 94, 'concurrent_native_processes': 1}
    persist(root / 'freeze.json', freeze)
    runs = []
    evidence = []

    def run(label, key, argv, success=True, expected_error=None, cwd=None):
        assert sha(executables[key].read_bytes()) == freeze['executable_sha256'][key]
        assert len(runs) < freeze['maximum_native_invocations'], 'Frozen native budget exceeded'
        cmd = [str(executables[key])] + [str(x) for x in argv]
        persist(root / (label + '.argv.json'), cmd)
        actual_cwd = Path.cwd().resolve() if cwd is None else Path(cwd).resolve(strict=True)
        persist(root / (label + '.cwd.json'), str(actual_cwd))
        start = time.monotonic()
        with (root / (label + '.stdout.log')).open('wb') as out, (root / (label + '.stderr.log')).open('wb') as err:
            proc = subprocess.Popen(cmd, stdout=out, stderr=err, start_new_session=True, cwd=actual_cwd)
            try:
                code = proc.wait(timeout=240)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                raise AssertionError(f'{label}: bounded invocation timed out; evidence retained')
        try:
            os.killpg(proc.pid, 0)
        except ProcessLookupError:
            pass
        else:
            raise AssertionError(f'{label}: process group survived')
        runs.append({'label': label, 'executable': key, 'exit': code, 'seconds': time.monotonic() - start,
                     'pid': proc.pid, 'cwd': str(actual_cwd), 'process_group_absent': True, 'expected_success': success})
        persist(root / 'runs.json', runs)
        assert code == (0 if success else 1), f'{label}: unexpected exit {code}; see raw logs'
        if not success:
            assert expected_error, 'Negative must name an expected clean rejection'
            stderr = (root / (label + '.stderr.log')).read_text()
            assert expected_error in stderr, f'{label}: missing expected rejection {expected_error}'
            assert 'allocator_leak=true' not in stderr, f'{label}: allocator leak'
            if key in ('oracle', 'old_oracle'):
                report = json.loads(Path(argv[argv.index('--report') + 1]).read_text())
                assert report['result'] == 'failed' and report['scene']['error_name']
            runs[-1]['expected_error'] = expected_error
            persist(root / 'runs.json', runs)

    if not projects:
        names = ('explore', 'tension', 'combat', 'dialogue')
        stems = ('harmony', 'bass', 'motif', 'percussion')
        for bpm, bar in BARS.items():
            inputs = root / f'inputs-{bpm}'
            inputs.mkdir()
            scenes = []
            for si, name in enumerate(names):
                entries = []
                for sj, stem in enumerate(stems):
                    index = si * 4 + sj
                    # Low-level non-silent periodic fixture, never encoded or
                    # decoded by this harness. Codec decoding belongs to oracle.
                    period = 96 + index * 8
                    cycle = [round(900 * math.sin(2 * math.pi * i / period)) for i in range(period)]
                    samples = b''.join(struct.pack('<h', cycle[i % period]) for i in range(bar * 4))
                    audio = (b'RIFF' + struct.pack('<I', 36 + len(samples)) + b'WAVEfmt ' +
                             struct.pack('<IHHIIHH', 16, 1, 1, 48000, 96000, 2, 16) + b'data' + struct.pack('<I', len(samples)) + samples)
                    filename = f'stem-{index}.wav'
                    (inputs / filename).write_bytes(audio)
                    entries.append({'name': stem, 'path': filename, 'license': 'Original deterministic qualification PCM; CC0'})
                scenes.append({'name': name, 'stems': entries})
            recipe = {'schema': 'bugu.sme.scene-recipe/constant-tempo-v1',
                      'profile': 'bounded-directed-constant-tempo/v1', 'bpm': bpm,
                      'generation': 81, 'project_name': f'qualification-{bpm}',
                      'timing': {'sample_rate_hz': 48000, 'channels': 1, 'loop_start': 0,
                                 'loop_end': bar * 4, 'entry_frame': 0, 'exit_frame': bar,
                                 'fade_frames': 6000, 'render_quantum': 256},
                      'preview_preset': 'two-cycles-v1', 'scenes': scenes}
            persist(inputs / 'recipe.json', recipe)
            persist(root / f'inputs-{bpm}-freeze.json', inventory(inputs))
            project = root / f'prepared-{bpm}'
            run(f'{bpm}-create', 'creator',
                ['create-scene', (inputs / 'recipe.json').relative_to(root), '--into', project.relative_to(root)],
                cwd=root)
            projects[bpm] = {'bpm': bpm, 'project': str(project), 'policy': str(project / 'constant-tempo-author.json'), 'route': [*names, names[0]]}
            sources[bpm] = inventory(project)
        persist(root / 'prepared-sources.json', {'projects': projects, 'sources': sources})

    for intention in intentions:
        bpm, sync, overlap, trigger = (intention[k] for k in ('bpm', 'sync', 'overlap', 'trigger'))
        p = projects[bpm]
        label = f'{bpm}-{sync}' + ('-overlap' if overlap else '')
        case = root / label
        case.mkdir()
        project, bundle, output = [case / n for n in ('project', 'bundle', 'render')]
        shutil.copytree(p['project'], project)
        audio = wav()
        (project / 'qualification-overlay.wav').write_bytes(audio)
        (project / 'project.toml').write_text(source_with_overlay((project / 'project.toml').read_text(), sync, audio))
        route = json.dumps(p['route'], separators=(',', ':'))
        route_file = project / 'qualification-route.json'
        route_file.write_text(route)
        policy = 'qualification-policy.json'
        shutil.copyfile(p['policy'], project / policy)
        publisher_args = ['--project', project, '--policy', policy, '--route', route_file.name,
                          '--output-dir', bundle, '--trigger-at-frame', trigger]
        run(label + '-publish', 'publisher', publisher_args)
        assert {x.name for x in bundle.iterdir()} == {'envelope.json', 'project.toml', 'overlay.json', 'overlay.wav', 'scene'}
        assert {x.name for x in (bundle / 'scene').iterdir()} == {'bank.smebank', 'scene-policy.json', 'scene-script.json', 'preview-provenance.json', 'manifest.json'}
        relocation = None
        if bpm == 150 and sync == 'next_bar' and not overlap:
            # Only harness-owned copies move. Retained prepared sources remain
            # intact; the consumer receives neither source path nor source bytes.
            original_project, original_bundle = project, bundle
            source_inventory, bundle_inventory = inventory(project), inventory(bundle)
            independent = root / 'independent-consumer-150-next_bar'
            independent.mkdir(exist_ok=False)
            bundle = independent / 'published-bundle'
            project = case / 'retained-author-source'
            original_bundle.rename(bundle)
            original_project.rename(project)
            assert not original_bundle.exists() and not original_project.exists()
            assert inventory(bundle) == bundle_inventory and inventory(project) == source_inventory
            relocation = {'original_bundle': str(original_bundle), 'relocated_bundle': str(bundle),
                          'original_author_source': str(original_project), 'retained_author_source': str(project),
                          'original_bundle_absent_before_consumer': True,
                          'original_author_source_absent_before_consumer': True,
                          'bundle_inventory_unchanged': True, 'source_inventory_unchanged': True,
                          'consumer_inputs': ['--bundle', str(bundle), '--output-dir', str(output)],
                          'oracle_source_read_only_after_consumer': str(project)}
            persist(case / 'relocation.json', relocation)
        run(label + '-consume', 'consumer', ['--bundle', bundle, '--output-dir', output])
        if relocation is not None:
            assert not original_bundle.exists() and not original_project.exists()
            assert inventory(bundle) == bundle_inventory and inventory(project) == source_inventory
            relocation['original_paths_still_absent_after_consumer'] = True
            relocation['retained_inputs_unchanged_after_consumer'] = True
            persist(case / 'relocation.json', relocation)
        assert {x.name for x in output.iterdir()} == OUTPUT
        oracle_report = case / 'oracle.json'
        oracle_args = ['--bundle', bundle, '--project', project, '--output-dir', output,
                       '--report', oracle_report, '--expected-route', route, '--expected-bpm', bpm]
        run(label + '-oracle', 'oracle', oracle_args)
        result = json.loads(oracle_report.read_text())
        assert result['schema'] == 'bugu.sme.scene-constant-tempo-stinger-oracle/v1' and result['result'] == 'passed'
        scene, detail = result['scene'], result['overlay']
        assert scene['metrics']['mismatched_samples'] == 0
        assert detail['compared_overlay_frames'] == 8192 and detail['compared_overlay_samples'] == 16384
        assert detail['onset_preceding_sample_compared'] and detail['terminal_following_sample_compared']
        report = json.loads((output / 'report.json').read_text())
        origin = report['scene']['stages'][0]['entry_frame']
        period = {'next_beat': BARS[bpm] // 4, 'next_bar': BARS[bpm]}.get(sync)
        onset = trigger + 128 if period is None else origin + ((trigger + 128 - origin + period - 1) // period) * period
        assert detail['independently_derived_onset'] == onset
        crossed = [t for t in report['scene']['transitions'] if onset <= t['onset_frame'] and onset + 8192 > t['settled_frame']]
        if overlap:
            assert crossed, 'Frozen overlap case did not cover a whole fade'
        evidence.append({'case': label, 'onset': onset, 'complete_fades_crossed': len(crossed), 'oracle_sha256': sha(oracle_report.read_bytes()), 'relocation': relocation})
        persist(root / 'cases.json', evidence)
        if sync == 'immediate' and not overlap:
            # Old fixed-only entry points must reject every explicit new profile,
            # even 120 BPM. Wrong expected BPM must also fail independently.
            old_args = list(publisher_args)
            old_args[old_args.index('--output-dir') + 1] = case / 'old-publish'
            run(label + '-old-publisher', 'old_publisher', old_args, False, 'UnsupportedConstantTempoOperation')
            assert not (case / 'old-publish').exists()
            run(label + '-old-consumer', 'old_consumer', ['--bundle', bundle, '--output-dir', case / 'old-render'], False, 'UnknownField')
            assert not list((case / 'old-render').rglob('*'))
            old_oracle_args = oracle_args[:-2]
            old_oracle_args[old_oracle_args.index('--report') + 1] = case / 'old-oracle.json'
            run(label + '-old-oracle', 'old_oracle', old_oracle_args, False, 'SceneGraphOracleFailed')
            assert json.loads((case / 'old-oracle.json').read_text())['scene']['error_name'] == 'UnknownField'
            wrong_args = list(oracle_args)
            wrong_args[-1] = 150 if bpm != 150 else 128
            wrong_args[wrong_args.index('--report') + 1] = case / 'wrong-bpm.json'
            run(label + '-wrong-bpm-oracle', 'oracle', wrong_args, False, 'SceneGraphOracleFailed')
            assert json.loads((case / 'wrong-bpm.json').read_text())['scene']['error_name'] == 'SceneGraphOracleMismatch'
        if bpm == 128 and sync == 'immediate' and not overlap:
            for mutation in ('bpm', 'unsupported-bpm', 'hash', 'inner-hash', 'capability', 'inventory', 'duplicate', 'bad-json', 'unsafe-path'):
                bad = case / ('tampered-' + mutation)
                shutil.copytree(bundle, bad)
                envelope_path = bad / 'envelope.json'
                envelope = json.loads(envelope_path.read_text())
                if mutation == 'bpm':
                    envelope['bpm'] = 150
                elif mutation == 'unsupported-bpm':
                    envelope['bpm'] = 126
                elif mutation == 'inner-hash':
                    envelope['scene_manifest']['sha256'] = '0' * 64
                elif mutation == 'unsafe-path':
                    envelope['audio']['file'] = '../overlay.wav'
                elif mutation == 'hash':
                    envelope['audio']['sha256'] = '0' * 64
                elif mutation == 'capability':
                    envelope['max_real_voices'] = 8
                elif mutation == 'inventory':
                    (bad / 'unexpected.txt').write_text('must reject')
                persist(envelope_path, envelope)
                if mutation == 'duplicate':
                    envelope_path.write_text(envelope_path.read_text().replace('{', '{\"bpm\":128,', 1))
                elif mutation == 'bad-json':
                    envelope_path.write_text('{')
                run(label + '-tampered-' + mutation, 'consumer', ['--bundle', bad, '--output-dir', case / ('reject-' + mutation)], False, REJECTIONS[mutation])
                assert not list((case / ('reject-' + mutation)).rglob('*')), 'Rejected input produced artifacts'
                neg_args = list(oracle_args)
                neg_args[neg_args.index('--bundle') + 1] = bad
                neg_args[neg_args.index('--report') + 1] = case / ('tampered-' + mutation + '-oracle.json')
                run(label + '-tampered-' + mutation + '-oracle', 'oracle', neg_args, False, 'SceneGraphOracleFailed')
                assert json.loads((case / ('tampered-' + mutation + '-oracle.json')).read_text())['scene']['error_name'] == freeze['negative_oracle_errors'][mutation]
    assert len(runs) == freeze['planned_native_invocations'], 'Frozen invocation count mismatch'
    for bpm, p in projects.items():
        assert inventory(Path(p['project'])) == sources[bpm], 'Input source changed'
    persist(root / 'qualification.json', {'schema': 'bugu.sme.constant-tempo-stinger-qualification/v1',
            'result': 'passed', 'positive_cases': len(evidence), 'native_invocations': len(runs),
            'cases': evidence, 'source_inputs_unchanged': True, 'scope': 'fresh offline native publisher/consumer and independent mixed PCM; no Web/device/release claim'})
    print(json.dumps({'result': 'passed', 'positive_cases': len(evidence), 'native_invocations': len(runs), 'root': str(root)}))


if __name__ == '__main__':
    main()
