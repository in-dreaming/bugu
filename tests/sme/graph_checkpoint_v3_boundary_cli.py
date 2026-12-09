#!/usr/bin/env python3
"""Verify native63+pending1 and64 checkpoint without weakening action bounds."""
import argparse
import json
from pathlib import Path
import subprocess
from graph_checkpoint_v3_cli import inventory, sha


def main():
    parser = argparse.ArgumentParser()
    for key in ('reader', 'checkpoint', 'saved63', 'saved64', 'evidence'):
        parser.add_argument('--' + key, type=Path, required=True)
    args = parser.parse_args()
    for key in vars(args):
        setattr(args, key, getattr(args, key).resolve())
    args.evidence.mkdir(parents=True, exist_ok=False)
    results = []

    def run(label, argv, success=True):
        result = subprocess.run([str(x) for x in argv], capture_output=True, timeout=180)
        for suffix, data in [('stdout', result.stdout), ('stderr', result.stderr)]:
            (args.evidence / f'{label}.{suffix}').write_bytes(data)
        (args.evidence / f'{label}.argv.json').write_text(json.dumps([str(x) for x in argv]))
        (args.evidence / f'{label}.exit').write_text(str(result.returncode) + '\n')
        assert (result.returncode == 0) == success, (label, result.stderr.decode())
        results.append({'label': label, 'exit': result.returncode})
        return json.loads(result.stdout) if success else None

    for count in (63, 64):
        root = getattr(args, f'saved{count}')
        original = inventory(root)
        old = run(f'read{count}', [args.reader, '--operation', 'read', '--project', root])
        plan = {'schema': 'bugu.sme.scene-edit/v3',
            'expected_project_sha256': old['base_project_sha256'],
            'expected_policy_sha256': old['policy_sha256'],
            'expected_provenance_sha256': old['authority_sha256'],
            'expected_revision': old['saved_revision'],
            'actions': [{'operation': 'set_node_position', 'expected_revision': old['document_revision'],
                'expected_source_sha256': old['draft_sha256'],
                'set_node_position': {'state': old['states'][0]['id'], 'x': 901, 'y': 902}}]}
        plan_path = args.evidence / f'plan{count}.json'
        plan_path.write_text(json.dumps(plan, separators=(',', ':')))
        draft = old
        if count == 63:
            draft = run('pending63plus1', [args.reader, '--operation', 'read', '--project', root, '--plan', plan_path])
        else:
            forbidden = args.evidence / 'never-published65'
            run('reject65th-action', [args.checkpoint, '--project', root, '--plan', plan_path, '--output-dir', forbidden], False)
            assert not forbidden.exists()
            assert 'ResourceLimitExceeded' in (args.evidence / 'reject65th-action.stderr').read_text()
        output = args.evidence / f'continued{count}'
        argv = [args.checkpoint, '--project', root, '--output-dir', output]
        if count == 63:
            argv += ['--plan', plan_path]
        receipt = run(f'checkpoint{count}', argv)
        assert receipt['source_history_actions'] == count
        assert receipt['plan_actions'] == (1 if count == 63 else 0)
        assert receipt['after_project_sha256'] == draft['draft_sha256']
        fresh = run(f'read-continued{count}', [args.reader, '--operation', 'read', '--project', output])
        assert fresh['document_revision'] == fresh['saved_revision'] == 1
        assert fresh['generation'] == 0 and not fresh['can_undo'] and not fresh['can_redo']
        assert fresh['draft_sha256'] == draft['draft_sha256']
        assert inventory(root) == original
    (args.evidence / 'summary.json').write_text(json.dumps({'status': 'passed', 'invocations': results,
        'checkpoint_sha256': sha(args.checkpoint.read_bytes())}, indent=2) + '\n')
    print(json.dumps({'status': 'passed', 'invocations': len(results)}))


if __name__ == '__main__':
    main()
