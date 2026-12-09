#!/usr/bin/env python3
"""Real separate checkpoint CLI and unchanged pinned V3 reader compatibility.
Inputs must be retained ordinary and Cue V3 fixtures; never modifies them.
Writes each raw invocation and a summary under a fresh evidence directory.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess


def sha(data):
    return hashlib.sha256(data).hexdigest()


def inventory(root):
    return {str(p.relative_to(root)): ('directory' if p.is_dir() else sha(p.read_bytes()))
            for p in sorted(root.rglob('*'))}


def main():
    parser = argparse.ArgumentParser()
    for key in ('checkpoint', 'reader', 'ordinary', 'cue', 'evidence'):
        parser.add_argument('--' + key, required=True, type=Path)
    args = parser.parse_args()
    for key in vars(args):
        setattr(args, key, getattr(args, key).resolve())
    args.evidence.mkdir(parents=True, exist_ok=False)
    results = []

    def run(label, argv, success=True):
        result = subprocess.run([str(x) for x in argv], capture_output=True, timeout=180)
        (args.evidence / (label + '.argv.json')).write_text(json.dumps([str(x) for x in argv]))
        (args.evidence / (label + '.stdout')).write_bytes(result.stdout)
        (args.evidence / (label + '.stderr')).write_bytes(result.stderr)
        (args.evidence / (label + '.exit')).write_text(str(result.returncode) + '\n')
        assert (result.returncode == 0) == success, (label, result.stderr.decode())
        results.append({'label': label, 'exit': result.returncode})
        return json.loads(result.stdout) if success else None

    def read(label, root, plan=None):
        argv = [args.reader, '--operation', 'read', '--project', root]
        if plan:
            argv += ['--plan', plan]
        return run(label, argv)

    for kind in ('ordinary', 'cue'):
        root = getattr(args, kind)
        before = inventory(root)
        old = read(kind + '-old-read', root)
        state_id = old['states'][0]['id']
        plan = {'schema': 'bugu.sme.scene-edit/v3',
                'expected_project_sha256': old['base_project_sha256'],
                'expected_policy_sha256': old['policy_sha256'],
                'expected_provenance_sha256': old['authority_sha256'],
                'expected_revision': old['saved_revision'],
                'actions': [{'operation': 'set_node_position',
                             'expected_revision': old['document_revision'],
                             'expected_source_sha256': old['draft_sha256'],
                             'set_node_position': {'state': state_id, 'x': 777, 'y': 555}}]}
        plan_file = args.evidence / (kind + '-plan.json')
        plan_file.write_text(json.dumps(plan, separators=(',', ':')))
        draft = read(kind + '-old-reader-draft', root, plan_file)
        output = args.evidence / (kind + '-continued')
        receipt = run(kind + '-checkpoint', [args.checkpoint, '--project', root,
                                            '--plan', plan_file, '--output-dir', output])
        assert receipt['schema'] == 'bugu.sme.graph-checkpoint-result/v1'
        assert receipt['original_modified'] is False and receipt['history_reset'] is True
        assert receipt['old_history_migrated'] is False and receipt['project_published'] is True
        for key, path in [('before_project_sha256', 'project.toml'),
                          ('before_policy_sha256', 'author-spec.json'),
                          ('before_provenance_sha256', 'source-provenance-v3.json'),
                          ('before_journal_sha256', '.sme-v3-history/journal.json')]:
            assert receipt[key] == sha((root / path).read_bytes())
        for key, path in [('after_project_sha256', 'project.toml'),
                          ('after_policy_sha256', 'author-spec.json'),
                          ('after_provenance_sha256', 'source-provenance-v3.json'),
                          ('after_journal_sha256', '.sme-v3-history/journal.json')]:
            assert receipt[key] == sha((output / path).read_bytes())
        assert receipt['plan_sha256'] == sha(plan_file.read_bytes())
        assert receipt['current_project_sha256'] == draft['draft_sha256'] == receipt['after_project_sha256']
        assert receipt['saved_revision'] == old['saved_revision']
        assert receipt['current_revision'] == draft['document_revision']
        assert receipt['source_generation'] == old['generation']
        assert receipt['plan_actions'] == 1
        fresh = read(kind + '-old-reader-continued', output)
        assert fresh['document_revision'] == fresh['saved_revision'] == 1
        assert fresh['generation'] == 0 and not fresh['can_undo'] and not fresh['can_redo'] and not fresh['dirty']
        assert fresh['draft_sha256'] == draft['draft_sha256']
        for field in ('states', 'edges', 'author_layout', 'initial_state', 'route', 'script_sha256', 'provenance_sha256', 'route_binding_sha256', 'cue_timing'):
            assert fresh.get(field) == draft.get(field), field
        assert (output / 'project.toml').read_bytes() == (output / '.sme-v3-history/origin.toml').read_bytes()
        for path, identity in before.items():
            if path in ('project.toml', 'source-provenance-v3.json', '.sme-v3-history/origin.toml', '.sme-v3-history/journal.json'):
                continue
            assert inventory(output)[path] == identity, path
        second = args.evidence / (kind + '-continued-again')
        run(kind + '-repeat', [args.checkpoint, '--project', output, '--output-dir', second])
        assert inventory(output) == inventory(second)
        assert inventory(root) == before
        run(kind + '-existing-rejected', [args.checkpoint, '--project', root, '--output-dir', output], False)
        # Invalid destination must not write in the retained fixture.
        run(kind + '-inside-rejected', [args.checkpoint, '--project', root, '--output-dir', root / 'never-created'], False)
        assert inventory(root) == before
        plan['route'] = [s['id'] for s in old['states']]
        route_file = args.evidence / (kind + '-route-plan.json')
        route_file.write_text(json.dumps(plan))
        route_out = args.evidence / (kind + '-route-forbidden')
        run(kind + '-route-rejected', [args.checkpoint, '--project', root, '--plan', route_file, '--output-dir', route_out], False)
        assert not route_out.exists()
        symlink = args.evidence / (kind + '-symlink')
        symlink.symlink_to(output, target_is_directory=True)
        run(kind + '-symlink-destination-rejected', [args.checkpoint, '--project', root, '--output-dir', symlink], False)
        run(kind + '-symlink-input-rejected', [args.checkpoint, '--project', symlink, '--output-dir', route_out], False)
        assert inventory(root) == before

    bad = args.evidence / 'malformed-authority'
    shutil.copytree(args.ordinary, bad)
    (bad / 'source-provenance-v3.json').write_text('{}')
    run('malformed-authority-rejected', [args.checkpoint, '--project', bad, '--output-dir', args.evidence / 'bad-output'], False)
    bad_media = args.evidence / 'malformed-media'
    shutil.copytree(args.ordinary, bad_media)
    authority = json.loads((bad_media / 'source-provenance-v3.json').read_text())
    media = bad_media / authority['sources'][-1]['path']
    media.write_bytes(b'not a wave')
    run('malformed-media-rejected', [args.checkpoint, '--project', bad_media, '--output-dir', args.evidence / 'bad-media-output'], False)
    (args.evidence / 'summary.json').write_text(json.dumps({'status': 'passed', 'invocations': results,
        'checkpoint_sha256': sha(args.checkpoint.read_bytes()), 'old_reader_sha256': sha(args.reader.read_bytes())}, indent=2) + '\n')
    print(json.dumps({'status': 'passed', 'invocations': len(results)}))


if __name__ == '__main__':
    main()
