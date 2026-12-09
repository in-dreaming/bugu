#!/usr/bin/env python3
"""Generate retained genuine cap fixtures only through pinned native read/save.
A checkpoint-created generation0 project is required as --source.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess


def main():
    parser = argparse.ArgumentParser()
    for key in ('reader', 'source', 'evidence'):
        parser.add_argument('--' + key, required=True, type=Path)
    parser.add_argument('--extend-to-63', action='store_true', help='Start from genuine generation6/history48 and save15 actions into generation7/history63')
    args = parser.parse_args()
    reader, root, evidence = args.reader.resolve(), args.source.resolve(), args.evidence.resolve()
    evidence.mkdir(parents=True, exist_ok=False)
    count = 0

    def run(label, operation, project, plan=None, output=None):
        nonlocal count
        argv = [str(reader), '--operation', operation, '--project', str(project)]
        if plan is not None:
            argv += ['--plan', str(plan)]
        if output is not None:
            argv += ['--output-dir', str(output)]
        result = subprocess.run(argv, capture_output=True, timeout=180)
        (evidence / (label + '.argv.json')).write_text(json.dumps(argv))
        (evidence / (label + '.stdout')).write_bytes(result.stdout)
        (evidence / (label + '.stderr')).write_bytes(result.stderr)
        (evidence / (label + '.exit')).write_text(str(result.returncode) + '\n')
        assert result.returncode == 0, (label, result.stderr.decode())
        count += 1
        return json.loads(result.stdout)

    initial = run('initial', 'read', root)
    assert initial['generation'] == (6 if args.extend_to_63 else 0)
    if not args.extend_to_63:
        assert initial['document_revision'] == 1
    saved63 = None
    for generation in (range(7, 8) if args.extend_to_63 else range(1, 9)):
        old = run(f'g{generation}-base', 'read', root)
        plan = {'schema': 'bugu.sme.scene-edit/v3',
                'expected_project_sha256': old['base_project_sha256'],
                'expected_policy_sha256': old['policy_sha256'],
                'expected_provenance_sha256': old['authority_sha256'],
                'expected_revision': old['saved_revision'], 'actions': []}
        current = old
        for action in range(1, 16 if args.extend_to_63 else 9):
            plan['actions'].append({'operation': 'set_node_position',
                'expected_revision': current['document_revision'],
                'expected_source_sha256': current['draft_sha256'],
                'set_node_position': {'state': old['states'][0]['id'], 'x': generation * 10 + action, 'y': 300}})
            path = evidence / f'g{generation}-a{action}.plan.json'
            path.write_text(json.dumps(plan, separators=(',', ':')))
            current = run(f'g{generation}-a{action}', 'read', root, path)
            if not args.extend_to_63 and generation == 8 and action == 7:
                saved63 = evidence / 'saved63'
                run('save63', 'save', root, path, saved63)
        output = evidence / f'generation{generation}-actions{63 if args.extend_to_63 else generation * 8}'
        run(f'g{generation}-save', 'save', root, path, output)
        root = output
    final = run('final', 'read', root)
    assert final['generation'] == (7 if args.extend_to_63 else 8)
    if args.extend_to_63:
        saved63 = root
    journal = json.loads((root / '.sme-v3-history/journal.json').read_text())
    total = sum(len(json.loads(g['plan'])['actions']) for g in journal['generations'])
    assert total == (63 if args.extend_to_63 else 64)
    old63 = run('final63', 'read', saved63)
    pending = {'schema': 'bugu.sme.scene-edit/v3',
        'expected_project_sha256': old63['base_project_sha256'],
        'expected_policy_sha256': old63['policy_sha256'],
        'expected_provenance_sha256': old63['authority_sha256'],
        'expected_revision': old63['saved_revision'],
        'actions': [{'operation': 'set_node_position', 'expected_revision': old63['document_revision'],
            'expected_source_sha256': old63['draft_sha256'],
            'set_node_position': {'state': old63['states'][0]['id'], 'x': 999, 'y': 999}}]}
    pending_path = evidence / 'saved63-pending1.plan.json'
    pending_path.write_text(json.dumps(pending, separators=(',', ':')))
    run('pending63-plus1', 'read', saved63, pending_path)
    summary = {'status': 'passed', 'invocations': count, 'saved63': str(saved63),
        'saved64': None if args.extend_to_63 else str(root), 'pending_plan': str(pending_path),
        'reader_sha256': hashlib.sha256(reader.read_bytes()).hexdigest()}
    (evidence / 'summary.json').write_text(json.dumps(summary, indent=2) + '\n')
    print(json.dumps(summary))


if __name__ == '__main__':
    main()
