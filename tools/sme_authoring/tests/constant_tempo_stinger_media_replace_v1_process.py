#!/usr/bin/env python3
"""Native, author-only qualification. No runtime/PCM playback qualification implied.
Usage: script REPLACEMENT AUTHOR LEGACY_AUTHOR MATRIX_ROOT FRESH_OUTPUT_ROOT
All subprocess argv, stdout and stderr are retained, including failures.
"""
import hashlib
import json
import os
import signal
from pathlib import Path
import struct
import subprocess
import sys
import wave


def sha(data):
    return hashlib.sha256(data).hexdigest()


def tree(root):
    return {str(p.relative_to(root)): ('link', str(p.readlink())) if p.is_symlink()
            else ('file', sha(p.read_bytes())) for p in root.rglob('*')
            if p.is_file() or p.is_symlink()}


def main(argv=None, pcm=None, guard=None):
    argv = sys.argv[1:] if argv is None else argv
    if len(argv) != 5:
        raise SystemExit(__doc__)
    replacement, author, legacy, matrix, output = [Path(x).absolute() for x in argv]
    for exe in (replacement, author, legacy):
        assert exe.is_file(), exe
    output.mkdir(parents=True, exist_ok=False)
    runs, skipped, watched = [], [], {}
    passed = False

    def watch(path):
        watched[path] = tree(path)

    def run(label, executable, args, reject=False, json_output=True):
        command = [str(executable), *map(str, args)]
        (output / (label + '.argv.json')).write_text(json.dumps(command))
        if guard is not None:
            guard(command)
        entry = {'label': label, 'expected_rejection': bool(reject), 'argv': command,
                 'status': 'starting', 'timeout_seconds': 240, 'cwd': str(output)}
        runs.append(entry)
        def persist():
            (output / 'runs.json').write_text(json.dumps(runs, indent=2))
        persist()
        outpath, errpath = output / (label + '.stdout.log'), output / (label + '.stderr.log')
        with outpath.open('wb') as stdout, errpath.open('wb') as stderr:
            p = subprocess.Popen(command, stdout=stdout, stderr=stderr, start_new_session=True, cwd=output)
            entry.update(pid=p.pid, pgid=p.pid, status='running')
            persist()
            try:
                p.wait(timeout=240)
            except subprocess.TimeoutExpired:
                entry['timed_out'] = True
                os.killpg(p.pid, signal.SIGTERM)
                try:
                    p.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(p.pid, signal.SIGKILL)
                    p.wait(timeout=5)
            entry.update(exit=p.returncode, status='exited')
        def absent(identifier, group=False):
            try:
                (os.killpg if group else os.kill)(identifier, 0)
                return False
            except ProcessLookupError:
                return True
        entry['pid_absent'] = absent(p.pid)
        entry['pgid_absent'] = absent(p.pid, True)
        entry['stdout_sha256'] = sha(outpath.read_bytes())
        entry['stderr_sha256'] = sha(errpath.read_bytes())
        persist()
        assert entry['pid_absent'] and entry['pgid_absent'], (label, 'process remains')
        assert not entry.get('timed_out'), (label, 'timeout')
        errors = {'wrong-profile': 'MissingOverlayMetadata', 'stale-binding': 'StaleGraphSource',
                  'input-hash': 'ReplacementMediaMismatch', 'malformed-wav': 'InvalidOverlayWave',
                  'overlong': 'ResourceLimitExceeded', 'same-bytes': 'UnchangedOverlayAudio',
                  'existing-destination': 'PathAlreadyExists', 'inside-project': 'OutputInsideProject',
                  'symlink-input': 'SourceReadFailed'}
        stderr_bytes = errpath.read_bytes()
        assert b'allocator_leak=true' not in stderr_bytes, (label, 'allocator leak')
        assert p.returncode == (1 if reject else 0), (label, p.returncode, stderr_bytes)
        if reject:
            expected = 'ProtectedOverlayMediaChanged' if label.startswith('old-set-guard-') else errors[label]
            assert ('.' + expected + ':').encode() in stderr_bytes, (label, expected, stderr_bytes)
            if executable == replacement:
                assert b'published=false' in stderr_bytes and b'allocator_leak=false' in stderr_bytes
            assert not outpath.read_bytes(), (label, 'refusal emitted success payload')
            return None
        return json.loads(outpath.read_bytes()) if json_output else outpath.read_text()

    def read(label, project):
        return run(label, author, ['--operation', 'read', '--project', project])

    def write(label, data):
        path = output / (label + '.json')
        path.write_text(json.dumps(data))
        return path

    def wav(label, frames, channels=1, rate=48000, width=2):
        path = output / (label + '.wav')
        with wave.open(str(path), 'wb') as f:
            f.setnchannels(channels)
            f.setsampwidth(width)
            f.setframerate(rate)
            seed = sum(label.encode())
            samples = b''.join(struct.pack('<h', ((i * (seed | 1) + seed * 17) % 24001) - 12000)
                               for i in range(frames)) if width == 2 else b'\x81' * frames
            f.writeframes(b''.join(samples[i:i + width] * channels for i in range(0, len(samples), width)))
        return path

    def request(d, audio, frames):
        definition = d['stinger_overlay']['definition']
        overlay = json.loads(definition)
        return {'schema': 'bugu.sme.constant-tempo-stinger-media-replace-request/v1',
                'expected_project_sha256': d['base_project_sha256'],
                'expected_policy_sha256': d['policy_sha256'],
                'expected_provenance_sha256': d['authority_sha256'],
                'expected_overlay_sha256': sha(definition.encode()),
                'expected_audio_sha256': overlay['audio_sha256'],
                'expected_revision': d['saved_revision'],
                'input_bytes': audio.stat().st_size, 'input_sha256': sha(audio.read_bytes()),
                'frames': frames, 'acknowledge_history_reset': True}

    def invoke(label, project, req, audio, dest=None, reject=False, extra=()):
        reqpath = write(label + '-request', req) if isinstance(req, dict) else req
        args = ['--project', project, '--request', reqpath, '--input', audio]
        args += ['--check-only'] if dest is None else ['--output-dir', dest]
        before_dirs = {str(p.relative_to(output)) for p in output.rglob('*') if p.is_dir()}
        result = run(label, replacement, [*args, *extra], reject)
        if reject or dest is None:
            assert before_dirs == {str(p.relative_to(output)) for p in output.rglob('*') if p.is_dir()}, label
        return result, reqpath

    def plan(d, actions):
        return {'schema': 'bugu.sme.scene-edit/v3',
                'expected_project_sha256': d['base_project_sha256'],
                'expected_policy_sha256': d['policy_sha256'],
                'expected_provenance_sha256': d['authority_sha256'],
                'expected_revision': d['saved_revision'], 'actions': actions}

    cases = []
    try:
        fixtures = matrix.parent / 'author-v1' / 'process-02'
        initialized = {}
        for bpm in (120, 125, 128, 144, 150):
            label = str(bpm)
            source = fixtures / (label + '-saved')
            assert source.is_dir(), source
            watch(source)
            d = read(label + '-original', source)
            assert not d['dirty'] and not d['source_dirty'] and not d['history_dirty']
            assert d['constant_tempo']['bpm'] == bpm
            frames = {128: 12288, 150: 16384}.get(bpm, 4096)
            audio = wav(label + '-replacement', frames)
            req = request(d, audio, frames)
            target = output / (label + '-published')
            receipt, rp = invoke(label + '-replace', source, req, audio, target)
            assert receipt['schema'] == 'bugu.sme.constant-tempo-stinger-media-replace-result/v1'
            assert receipt['compile_validation'] == 'constant_tempo_stinger_inner'
            assert receipt['runtime_qualified'] is False
            assert receipt['request_sha256'] == sha(rp.read_bytes())
            assert receipt['before_overlay_sha256'] == req['expected_overlay_sha256']
            assert receipt['before_audio_sha256'] == req['expected_audio_sha256']
            assert receipt['after_audio_sha256'] == req['input_sha256']
            assert receipt['frames'] == frames and receipt['input_bytes'] == audio.stat().st_size
            assert receipt['lineage']['history_reset'] is True
            assert receipt['lineage']['original_modified'] is False
            fresh = read(label + '-read-fresh', target)
            assert fresh['generation'] == 0 and fresh['saved_revision'] == fresh['document_revision'] == 1
            assert not fresh['dirty'] and not fresh['source_dirty'] and not fresh['history_dirty']
            for field in ('constant_tempo', 'states', 'edges', 'route'):
                assert fresh[field] == d[field], field
            assert (target / '.sme-v3-history/origin.toml').read_bytes() == (target / 'project.toml').read_bytes()
            assert json.loads((target / '.sme-v3-history/journal.json').read_bytes())['generations'] == []
            assert not fresh['can_undo'] and not fresh['can_redo']
            definition = json.loads(fresh['stinger_overlay']['definition'])
            assert definition['frames'] == frames
            assert sha(fresh['stinger_overlay']['definition'].encode()) == receipt['after_overlay_sha256']
            assert definition['audio_sha256'] == sha(audio.read_bytes())
            assert (target / definition['source_path']).read_bytes() == audio.read_bytes()
            assert fresh['states'] == d['states']
            original_overlay = json.loads(d['stinger_overlay']['definition'])
            assert receipt['before_frames'] == original_overlay['frames']
            assert receipt['media_path'] == definition['source_path'] == original_overlay['source_path']
            for k, v in original_overlay.items():
                if k not in ('source_path', 'audio_sha256', 'frames'):
                    assert definition[k] == v
            rewritten = {'project.toml', 'source-provenance-v3.json',
                         original_overlay['source_path'], definition['source_path']}
            published_tree = tree(target)
            assert set(published_tree) == set(watched[source]), 'unexpected output inventory'
            lineage = receipt['lineage']
            for prefix, directory in [('before', source), ('after', target)]:
                for field, name in [('project', 'project.toml'), ('policy', 'author-spec.json'),
                                    ('provenance', 'source-provenance-v3.json'),
                                    ('journal', '.sme-v3-history/journal.json')]:
                    assert lineage[prefix + '_' + field + '_sha256'] == sha((directory / name).read_bytes())
            assert lineage['source_generation'] == d['generation']
            assert lineage['plan_sha256'] == d['plan_sha256']
            original_journal = json.loads((source / '.sme-v3-history/journal.json').read_bytes())
            assert lineage['source_history_actions'] == sum(len(json.loads(g['plan'])['actions']) for g in original_journal['generations'])
            assert lineage['saved_revision'] == lineage['current_revision'] == d['saved_revision']
            assert lineage['current_project_sha256'] == d['base_project_sha256']
            assert lineage['project_published'] and not lineage['old_history_migrated']
            assert lineage['final_revision'] == 1 and lineage['generation'] == lineage['history_actions'] == lineage['plan_actions'] == 0
            assert not lineage['can_undo'] and not lineage['can_redo']
            for name, entry in watched[source].items():
                if name not in rewritten and not name.startswith('.sme-v3-history/'):
                    assert published_tree.get(name) == entry, ('retained bytes', name)
            changed_definition = dict(definition, sync='next_beat' if definition['sync'] != 'next_beat' else 'next_bar')
            actions = [{'operation': 'set_stinger_overlay', 'expected_revision': fresh['document_revision'],
                        'expected_source_sha256': fresh['draft_sha256'],
                        'set_stinger_overlay': {'definition': json.dumps(changed_definition, separators=(',', ':'))}}]
            pp = write(label + '-edit-plan', plan(fresh, actions))
            changed = run(label + '-edit', author, ['--operation', 'apply', '--project', target, '--plan', pp])
            actions.append({'operation': 'undo', 'expected_revision': changed['document_revision'],
                            'expected_source_sha256': changed['draft_sha256']})
            pp = write(label + '-undo-plan', plan(fresh, actions))
            undone = run(label + '-undo', author, ['--operation', 'apply', '--project', target, '--plan', pp])
            assert undone['draft_sha256'] == fresh['draft_sha256']
            actions.append({'operation': 'redo', 'expected_revision': undone['document_revision'],
                            'expected_source_sha256': undone['draft_sha256']})
            pp = write(label + '-redo-plan', plan(fresh, actions))
            redone = run(label + '-redo', author, ['--operation', 'apply', '--project', target, '--plan', pp])
            assert redone['draft_sha256'] == changed['draft_sha256']
            saved = output / (label + '-saved')
            run(label + '-save', author, ['--operation', 'save', '--project', target, '--plan', pp, '--output-dir', saved])
            reopened = read(label + '-reopen', saved)
            assert reopened['draft_sha256'] == changed['draft_sha256'] and reopened['can_undo']
            watch(target)
            initialized[bpm] = (source, d, audio, req)
            if bpm in (128, 150):
                cases.append({'bpm': bpm, 'before': source, 'after': target})
        project, d, audio, req = initialized[120]
        # Retained, authenticated ordinary constant-tempo project without Stinger metadata.
        ordinary = matrix.parent / 'author-v1' / 'layout-omission' / 'ordinary-initialized'
        assert ordinary.is_dir(), ordinary
        watch(ordinary)
        ordinary_authority = json.loads((ordinary / 'source-provenance-v3.json').read_bytes())
        ordinary_req = dict(req,
            expected_project_sha256=sha((ordinary / 'project.toml').read_bytes()),
            expected_policy_sha256=sha((ordinary / 'author-spec.json').read_bytes()),
            expected_provenance_sha256=sha((ordinary / 'source-provenance-v3.json').read_bytes()),
            expected_revision=ordinary_authority['saved_revision'])
        invoke('wrong-profile', ordinary, ordinary_req, audio, reject=True)
        invoke('stale-binding', project, dict(req, expected_project_sha256='0' * 64), audio, reject=True)
        invoke('input-hash', project, dict(req, input_sha256='0' * 64), audio, reject=True)
        malformed = output / 'malformed.wav'
        malformed.write_bytes(b'not a WAV')
        invoke('malformed-wav', project, request(d, malformed, 1), malformed, reject=True)
        long_audio = wav('overlong', 48001)
        invoke('overlong', project, request(d, long_audio, 48001), long_audio, reject=True)
        overlay = json.loads(d['stinger_overlay']['definition'])
        same = output / 'same.wav'
        same.write_bytes((project / overlay['source_path']).read_bytes())
        invoke('same-bytes', project, request(d, same, overlay['frames']), same, reject=True)
        existing = output / 'existing-destination'
        existing.mkdir()
        (existing / 'keep.txt').write_text('retained')
        invoke('existing-destination', project, req, audio, existing, reject=True)
        assert (existing / 'keep.txt').read_text() == 'retained'
        invoke('inside-project', project, req, audio, project / 'nested-output', reject=True)
        assert not (project / 'nested-output').exists()
        link = output / 'linked-input.wav'
        link.symlink_to(audio)
        invoke('symlink-input', project, req, link, reject=True)
        for key, value in [('frames', overlay['frames'] + 1), ('source_path', 'different.wav'), ('audio_sha256', '0' * 64)]:
            changed_overlay = dict(overlay)
            changed_overlay[key] = value
            action = {'operation': 'set_stinger_overlay', 'expected_revision': d['document_revision'],
                      'expected_source_sha256': d['draft_sha256'],
                      'set_stinger_overlay': {'definition': json.dumps(changed_overlay)}}
            pp = write('protected-' + key, plan(d, [action]))
            run('old-set-guard-' + key, author, ['--operation', 'apply', '--project', project, '--plan', pp], True)
        assert len(runs) == 52, len(runs)
        if pcm is not None:
            pcm(output / 'pcm', cases, run)
            assert len(runs) == 64, len(runs)
        for source, before in watched.items():
            assert tree(source) == before, ('immutable source changed', str(source))
        passed = True
    finally:
        (output / 'summary.json').write_text(json.dumps({'passed': passed,
            'scope': 'author_only_not_runtime', 'run_count': len(runs),
            'expected_rejections': sum(x['expected_rejection'] for x in runs),
            'skipped': skipped, 'runs': runs}, indent=2))
    print('PASS: native media replacement qualification; ' + str(len(runs)) + ' processes')


if __name__ == '__main__':
    main()
