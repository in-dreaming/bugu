#!/usr/bin/env python3
"""Fresh author process qualification against retained five-BPM native fixtures.
Usage: script AUTHOR LEGACY_AUTHOR MATRIX_ROOT FRESH_OUTPUT_ROOT
No runtime/PCM qualification is implied by these author-only checks.
"""
import hashlib
import json
from pathlib import Path
import subprocess
import sys


def main():
    author, legacy, matrix, output = map(Path, sys.argv[1:])
    output.mkdir(parents=True, exist_ok=False)
    results = []

    def run(label, executable, args, error=None):
        command = [str(executable), *map(str, args)]
        p = subprocess.run(command, capture_output=True, timeout=180)
        (output / (label + '.argv.json')).write_text(json.dumps(command))
        (output / (label + '.stdout.log')).write_bytes(p.stdout)
        (output / (label + '.stderr.log')).write_bytes(p.stderr)
        results.append({'label': label, 'exit': p.returncode})
        if error:
            assert p.returncode != 0 and error.encode() in p.stderr, (label, p.stderr)
            return
        assert p.returncode == 0, (label, p.stderr)
        return json.loads(p.stdout)

    def snapshot(value):
        assert value['constant_tempo_stinger_edit']['schema'] == 'bugu.sme.constant-tempo-stinger-edit/v1'
        assert value['layer_gain_edit'] and value['stinger_overlay']
        assert value['constant_tempo_stinger_arrangement']['schema'] == 'bugu.sme.constant-tempo-stinger-arrangement/v1'
        for key in ['author_layout', 'layer_membership_edit', 'layer_sound_swap', 'initial_state_edit']:
            assert key in value, key
        for key in ['constant_tempo_edit', 'constant_tempo_checkpoint', 'constant_tempo_media_update']:
            assert key not in value, key
        return value

    def plan(d, actions):
        return {'schema': 'bugu.sme.scene-edit/v3', 'expected_project_sha256': d['base_project_sha256'], 'expected_policy_sha256': d['policy_sha256'], 'expected_provenance_sha256': d['authority_sha256'], 'expected_revision': d['saved_revision'], 'actions': actions}

    for bpm in [120, 125, 128, 144, 150]:
        label = str(bpm)
        source = matrix / (label + '-next_beat') / 'project'
        # Later qualification matrices retain the input under a descriptive name.
        if not source.exists():
            source = matrix / (label + '-next_beat') / 'retained-author-source'
        before = {str(p.relative_to(source)): hashlib.sha256(p.read_bytes()).hexdigest() for p in source.rglob('*') if p.is_file()}
        fresh = output / (label + '-initialized')
        args = ['--operation', 'init', '--project', source, '--policy', 'qualification-policy.json', '--output-dir', fresh]
        receipt = run(label + '-init', author, args)
        assert receipt['schema'] == 'bugu.sme.constant-tempo-stinger-edit-project-result/v1'
        assert receipt['compile_validation'] == 'constant_tempo_stinger_inner' and receipt['runtime_qualified'] is False
        run(label + '-legacy-reject', legacy, [*args[:-1], output / (label + '-legacy')], 'UnsupportedConstantTempoOperation')
        d = snapshot(run(label + '-read', author, ['--operation', 'read', '--project', fresh]))
        snapshot(run(label + '-preview', author, ['--operation', 'preview', '--project', fresh]))
        definition = json.loads(d['stinger_overlay']['definition'])
        definition['sync'] = 'next_bar'
        action = {'operation': 'set_stinger_overlay', 'expected_revision': d['document_revision'], 'expected_source_sha256': d['draft_sha256'], 'set_stinger_overlay': {'definition': json.dumps(definition, separators=(',', ':'))}}
        plan_file = output / (label + '-plan.json')
        plan_file.write_text(json.dumps(plan(d, [action])))
        changed = snapshot(run(label + '-apply', author, ['--operation', 'apply', '--project', fresh, '--plan', plan_file]))
        undo = {'operation': 'undo', 'expected_revision': changed['document_revision'], 'expected_source_sha256': changed['draft_sha256']}
        plan_file.write_text(json.dumps(plan(d, [action, undo])))
        undone = snapshot(run(label + '-undo', author, ['--operation', 'apply', '--project', fresh, '--plan', plan_file]))
        assert undone['draft_sha256'] == d['draft_sha256']
        redo = {'operation': 'redo', 'expected_revision': undone['document_revision'], 'expected_source_sha256': undone['draft_sha256']}
        plan_file.write_text(json.dumps(plan(d, [action, undo, redo])))
        redone = snapshot(run(label + '-redo', author, ['--operation', 'apply', '--project', fresh, '--plan', plan_file]))
        assert redone['draft_sha256'] == changed['draft_sha256']
        state = redone['states'][0]
        layer = state['layers'][0]
        gain = {'operation': 'set_layer_gain', 'expected_revision': redone['document_revision'], 'expected_source_sha256': redone['draft_sha256'], 'set_layer_gain': {'state': state['id'], 'segment': state['segment_id'], 'layer': layer['id'], 'expected_gain_db': layer['gain_db'], 'gain_db': -6}}
        actions = [action, undo, redo, gain]
        plan_file.write_text(json.dumps(plan(d, actions)))
        changed = snapshot(run(label + '-gain', author, ['--operation', 'apply', '--project', fresh, '--plan', plan_file]))
        assert changed['states'][0]['layers'][0]['gain_db'] == -6
        negative = output / (label + '-negative-plan.json')
        protected = dict(definition, frames=definition['frames'] + 1)
        bad_action = dict(action, set_stinger_overlay={'definition': json.dumps(protected)})
        negative.write_text(json.dumps(plan(d, [bad_action])))
        run(label + '-protected-media-reject', author, ['--operation', 'apply', '--project', fresh, '--plan', negative], 'ProtectedOverlayMediaChanged')
        bad_action = dict(action, expected_revision=999)
        negative.write_text(json.dumps(plan(d, [bad_action])))
        run(label + '-stale-reject', author, ['--operation', 'apply', '--project', fresh, '--plan', negative], 'StaleRevision')
        bad_action = {'operation': 'set_fixed_sidechain', 'expected_revision': d['document_revision'], 'expected_source_sha256': d['draft_sha256'], 'set_fixed_sidechain': {'definition': '{}'}}
        negative.write_text(json.dumps(plan(d, [bad_action])))
        run(label + '-unsupported-edit-reject', author, ['--operation', 'apply', '--project', fresh, '--plan', negative], 'UnsupportedConstantTempoStingerOperation')
        snapshot(run(label + '-after-failures', author, ['--operation', 'read', '--project', fresh]))
        no_overlay = matrix / ('prepared-' + label)
        run(label + '-missing-overlay-reject', author, ['--operation', 'init', '--project', no_overlay, '--policy', 'constant-tempo-author.json', '--output-dir', output / (label + '-missing')], 'MissingOverlayMetadata')
        saved = output / (label + '-saved')
        run(label + '-save', author, ['--operation', 'save', '--project', fresh, '--plan', plan_file, '--output-dir', saved])
        reopened = snapshot(run(label + '-reopen', author, ['--operation', 'read', '--project', saved]))
        assert reopened['draft_sha256'] == changed['draft_sha256'] and reopened['can_undo']
        saved_again = output / (label + '-saved-again')
        receipt = run(label + '-no-action-save', author, ['--operation', 'save', '--project', saved, '--output-dir', saved_again])
        assert receipt['compile_validation'] == 'constant_tempo_stinger_inner'
        snapshot(run(label + '-no-action-reopen', author, ['--operation', 'read', '--project', saved_again]))
        run(label + '-build-reject', author, ['--operation', 'build', '--project', saved, '--output-dir', output / (label + '-bad-build')], 'OverlayRequiresExplicitBundle')
        after = {str(p.relative_to(source)): hashlib.sha256(p.read_bytes()).hexdigest() for p in source.rglob('*') if p.is_file()}
        assert before == after
    (output / 'summary.json').write_text(json.dumps({'passed': True, 'scope': 'author_only_not_runtime', 'runs': results}, indent=2))
    print('PASS: five BPM author init/read/preview/edit/undo/redo/save/replay and legacy rejection')


if __name__ == '__main__':
    main()
