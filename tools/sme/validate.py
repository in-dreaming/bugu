#!/usr/bin/env python3
"""Bounded SME checks; a green subset never qualifies the full product."""
from __future__ import annotations
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import time
import threading
import tempfile
import platform
import shutil

SCHEMA = 1
MIN_FREE_BYTES = 12 * 1024 * 1024 * 1024
# Keep owners reachable while Python lives; this is NOT cross-process custody.
# On uncertain failure the CLI stops, retains evidence, and may leave descendants.
RETAINED_CUSTODY = []
ENV_KEYS = {'PATH', 'HOME', 'USERPROFILE', 'SystemRoot', 'SYSTEMROOT', 'ComSpec',
            'COMSPEC', 'PATHEXT', 'TMP', 'TEMP', 'TMPDIR', 'NUMBER_OF_PROCESSORS',
            'ZIG_GLOBAL_CACHE_DIR', 'LANG', 'LC_ALL'}
NAME = re.compile(r'^sme-[a-z0-9-]+$')

def child_environment(source):
    # Never inherit credentials or any opt-in recording/device/test switch.
    return {k: v for k, v in source.items() if k in ENV_KEYS}

def load_manifest(path):
    raw = path.read_bytes()
    value = json.loads(raw)
    if value.get('schema_version') != SCHEMA:
        raise ValueError('unsupported manifest schema')
    if set(value['tasks']) != {f'TASK-{n:03}' for n in range(1, 28)}:
        raise ValueError('original 27-task coverage is incomplete')
    targets = value['profiles']['cloud-unit']['targets']
    if not targets or len(targets) != len(set(targets)) or not all(NAME.fullmatch(x) for x in targets):
        raise ValueError('invalid explicit target allowlist')
    for task in value['tasks'].values():
        if task.get('required') is not True or task.get('status') not in {'not_run', 'blocked'}:
            raise ValueError('unchecked product requirements cannot start passed')
    return value, hashlib.sha256(raw).hexdigest()

def output_directory(root, relative):
    path = Path(relative)
    if path.is_absolute() or '..' in path.parts or path.parts[:2] != ('zig-out', 'sme-validation'):
        raise ValueError('output must be beneath repository zig-out/sme-validation')
    root = root.resolve()
    resolved = (root / path).resolve()
    if not resolved.is_relative_to(root / 'zig-out' / 'sme-validation'):
        raise ValueError('output escapes validation directory')
    return resolved

def command(zig, target, optimize):
    if not NAME.fullmatch(target) or optimize not in {'Debug', 'ReleaseSafe'}:
        raise ValueError('invalid command')
    return [zig, 'build', target, '-Doptimize=' + optimize, '-j1',
            '--test-timeout', '120s', '--summary', 'all']

def run_check(argv, cwd, env, timeout, expected_stdout=None):
    # Drain privately with fixed memory and an explicit total-output cap.
    start = time.monotonic()
    is_build = len(argv) > 1 and argv[1] == "build"
    try:
        free = shutil.disk_usage(cwd).free if is_build else None
    except OSError:
        return {'status':'failed', 'reason':'disk_preflight_unavailable',
                'exit_code':None, 'process_started':False, 'timeout':False,
                'custody_unknown':False, 'child_reaped':False, 'reader_joined':False,
                'summary':None}
    if is_build and free < MIN_FREE_BYTES:
        return {'status':'failed', 'reason':'insufficient_disk_before_launch',
                'exit_code':None, 'process_started':False, 'timeout':False,
                'custody_unknown':False, 'child_reaped':False, 'reader_joined':False,
                'free_bytes':free, 'required_free_bytes':MIN_FREE_BYTES, 'summary':None}
    kwargs = {'start_new_session': True} if os.name == 'posix' else {'creationflags': subprocess.CREATE_NEW_PROCESS_GROUP}
    process = subprocess.Popen(argv, cwd=cwd, env=env, stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, **kwargs)
    try:
        return supervise_owned(process, start, argv, cwd, env, timeout, expected_stdout)
    except Exception:
        # Only Popen errors escape as process_unavailable. Any later exception
        # has a live/uncertain owner and must fail-stop, never launch next work.
        RETAINED_CUSTODY.append((process, process.stdout, cwd))
        return {'status':'failed', 'reason':'post_spawn_supervision_failed',
                'exit_code':None,
                'timeout':False, 'custody_unknown':True, 'child_reaped':False,
                'reader_joined':False, 'summary':None,
                'cleanup_contract':'unknown may leave descendants after CLI exit'}

def supervise_owned(process, start, argv, cwd, env, timeout, expected_stdout):
    tail = bytearray()
    excessive = threading.Event()
    cleanup_errors = []
    reader_errors = []
    def stop_owned_tree():
        try:
            if os.name == 'posix':
                try: os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError: pass
            else:
                killed = subprocess.run(['taskkill', '/PID', str(process.pid), '/T', '/F'],
                    env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                    check=False, timeout=10)
                if killed.returncode: cleanup_errors.append('termination_failed')
                # taskkill plus leader wait cannot prove Windows descendant exit.
                cleanup_errors.append('windows_tree_exit_unverified')
        except (OSError, subprocess.TimeoutExpired):
            cleanup_errors.append('termination_unknown')
    def drain():
        total = 0
        try:
            while True:
                chunk = process.stdout.read(8192)
                if not chunk: break
                total += len(chunk)
                tail.extend(chunk)
                if len(tail) > 65536: del tail[:-65536]
                if total > 8 * 1024 * 1024:
                    excessive.set()
                    stop_owned_tree()
                    break
        except OSError:
            reader_errors.append('output_read_failed')
    reader = threading.Thread(target=drain, daemon=True)
    reader.start()
    timed_out = False
    reaped = False
    try:
        process.wait(timeout=timeout)
        reaped = True
    except subprocess.TimeoutExpired:
        timed_out = True
        stop_owned_tree()
        try:
            process.wait(timeout=10)
            reaped = True
        except subprocess.TimeoutExpired:
            cleanup_errors.append('child_not_reaped')
    reader.join(timeout=5)
    incomplete = reader.is_alive()
    if incomplete:
        stop_owned_tree()
        reader.join(timeout=5)
    reader_joined = not reader.is_alive()
    if reader_joined: process.stdout.close()
    # Unresolved custody is terminal for the whole wrapper, never permission to
    # launch another target. A kill request is not evidence of reap/join.
    custody_unknown = not reaped or not reader_joined or bool(cleanup_errors)
    if custody_unknown:
        RETAINED_CUSTODY.append((process, reader, tail, cwd))
    text = bytes(tail).decode('utf-8', 'replace')
    if timed_out or excessive.is_set() or incomplete or process.returncode:
        label = argv[2] if len(argv) > 2 and NAME.fullmatch(argv[2]) else 'process-failure'
        # Bounded private diagnostic outside the public artifact directory.
        try:
            private = Path(cwd) / '.zig-cache' / 'sme-validation-private'
            private.mkdir(parents=True, exist_ok=True)
            (private / (label + '.log')).write_bytes(bytes(tail))
        except OSError:
            pass  # Never turn an actual failed command into a passing result.
    summary = re.findall(r'Build Summary: ([0-9]+)/([0-9]+) steps succeeded(?:; ([0-9]+)/([0-9]+) tests passed \(([0-9]+) skipped\))?', text)
    facts = None
    if summary:
        fields = summary[-1]
        facts = {'steps_passed': int(fields[0]), 'steps_total': int(fields[1])}
        if fields[2]: facts.update(tests_passed=int(fields[2]), tests_total=int(fields[3]), tests_skipped=int(fields[4]))
    expected_output_match = expected_stdout is None or bytes(tail) == expected_stdout
    return {'status': 'failed' if not expected_output_match or timed_out or excessive.is_set() or incomplete or reader_errors or custody_unknown or process.returncode else 'passed',
            'exit_code': process.returncode, 'timeout': timed_out, 'output_limit': excessive.is_set(), 'output_incomplete': incomplete,
            'expected_output_match': expected_output_match, 'child_reaped': reaped, 'reader_joined': reader_joined, 'custody_unknown': custody_unknown,
            'termination_errors': cleanup_errors, 'reader_errors': reader_errors,
            'cleanup_contract': 'leader_and_reader_only; unknown may leave descendants after CLI exit',
            'elapsed_seconds': round(time.monotonic() - start, 3), 'summary': facts}

def assemble(manifest, manifest_hash, results, commit, optimize):
    successful = bool(results) and all(x['status'] == 'passed' for x in results)
    expected = manifest['profiles']['cloud-unit']['targets']
    successful = successful and [x['target'] for x in results] == expected
    tasks = {name: dict(info) for name, info in manifest['tasks'].items()}
    # A target run is evidence, not authority to turn the larger task green.
    for info in tasks.values():
        info['subset_checks'] = [x['target'] for x in results if x['target'] in info.get('registered_targets', []) and x['status'] == 'passed']
    return {'schema_version': SCHEMA, 'manifest_sha256': manifest_hash,
            'source_commit': commit, 'profile': 'cloud-unit', 'optimize': optimize,
            'bounded_profile_status': 'passed' if successful else 'failed',
            'release_status': 'not_qualified', 'tasks': tasks, 'checks': results,
            'limitations': manifest['limitations']}

def atomic_write(path, payload):
    # Replace, never follow a pre-existing file symlink. All temporary files are
    # created in the already checked output directory and are removed on error.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix='.pending-', delete=False) as stream:
        pending = Path(stream.name)
        stream.write(payload)
    try: os.replace(pending, path)
    finally:
        if pending.exists(): pending.unlink()

def write_report(out, report):
    # Only generated typed fields; never command output, environment or paths.
    atomic_write(out / 'report.json', (json.dumps(report, indent=2) + '\n').encode())
    payload = (out / 'report.json').read_bytes()
    atomic_write(out / 'artifact-manifest.json', (json.dumps({'schema_version': SCHEMA, 'files': [{'path': 'report.json', 'visibility': 'public', 'sha256': hashlib.sha256(payload).hexdigest(), 'bytes': len(payload)}]}, indent=2) + '\n').encode())


def registered_tree_matches(root, tree):
    expected = {}
    for entry in tree.split(b'\0'):
        if not entry: continue
        meta, raw_path = entry.split(b'\t', 1)
        mode, kind, blob = meta.decode().split()
        path = raw_path.decode()
        if path.endswith('.zon'):
            if mode not in {'100644','100755'} or kind != 'blob': return False
            expected[path] = blob
    actual = {p.relative_to(root).as_posix(): p for p in (root/'build_support/sme_tasks').glob('*.zon')}
    if set(actual) != set(expected): return False
    for path, file in actual.items():
        if file.is_symlink() or not file.is_file(): return False
        data = file.read_bytes()
        digest = hashlib.sha1(b'blob ' + str(len(data)).encode() + b'\0' + data).hexdigest()
        if digest != expected[path]: return False
    return True

def registration_matches(root, commit, env):
    result = subprocess.run(['git','ls-tree','-rz',commit,'build_support/sme_tasks'],cwd=root,env=env,capture_output=True,timeout=10)
    return result.returncode == 0 and registered_tree_matches(root, result.stdout)

def main(argv=None, runner=run_check):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zig', default='zig')
    parser.add_argument('--optimize', choices=['Debug', 'ReleaseSafe'], default='Debug')
    parser.add_argument('--out', default='zig-out/sme-validation/cloud-unit')
    parser.add_argument('--timeout-seconds', type=int, default=1800)
    parser.add_argument('--require-release', action='store_true')
    args = parser.parse_args(argv)
    if not 1 <= args.timeout_seconds <= 3600: parser.error('timeout must be 1..3600 seconds')
    root = Path(__file__).resolve().parents[2]
    manifest, digest = load_manifest(Path(__file__).with_name('validation_manifest.json'))
    out = output_directory(root, args.out)
    out.mkdir(parents=True, exist_ok=True)
    env = child_environment(os.environ)
    revision = subprocess.run(['git', 'rev-parse', 'HEAD'], cwd=root, env=env, capture_output=True, text=True, check=False, timeout=10)
    commit = revision.stdout.strip() if revision.returncode == 0 else 'unavailable'
    if not re.fullmatch('[0-9a-f]{40}', commit): raise ValueError('invalid source revision')
    dirty = subprocess.run(['git', 'status', '--porcelain', '--untracked-files=no'], cwd=root, env=env, capture_output=True, text=True, check=False, timeout=10)
    if dirty.returncode != 0 or dirty.stdout.strip(): raise ValueError('tracked source must be clean for attributed validation')
    if not registration_matches(root, commit, env): raise ValueError('registered build fragments differ from commit')
    version = run_check([args.zig, 'version'], root, env, 10, expected_stdout=b'0.16.0\n')
    if version['status'] != 'passed':
        report = assemble(manifest, digest, [], commit, args.optimize)
        report['toolchain_preflight'] = version
        write_report(out, report)
        return 1
    def current_source_matches():
        revision = subprocess.run(['git','rev-parse','HEAD'],cwd=root,env=env,capture_output=True,text=True,timeout=10)
        dirty = subprocess.run(['git','status','--porcelain','--untracked-files=no'],cwd=root,env=env,capture_output=True,text=True,timeout=10)
        return revision.returncode == 0 and revision.stdout.strip() == commit and dirty.returncode == 0 and not dirty.stdout.strip() and registration_matches(root, commit, env)
    def attributed_report(results):
        report = assemble(manifest, digest, results, commit, args.optimize)
        report['toolchain'] = {'zig_version':'0.16.0','platform':platform.system(),'machine':platform.machine()}
        report['source_unchanged'] = current_source_matches()
        if not report['source_unchanged']: report['bounded_profile_status'] = 'failed'
        return report
    results = []
    for target in manifest['profiles']['cloud-unit']['targets']:
        try: result = runner(command(args.zig, target, args.optimize), root, env, args.timeout_seconds)
        except OSError: result = {'status': 'failed', 'reason': 'process_unavailable', 'exit_code': None, 'timeout': False, 'summary': None}
        result['target'] = target
        results.append(result)
        write_report(out, attributed_report(results))
        print(json.dumps({'target': target, 'status': result['status']}), flush=True)
        if result.get('custody_unknown', False) or result.get('reason') in {'insufficient_disk_before_launch', 'disk_preflight_unavailable'}: break
    report = attributed_report(results)
    write_report(out, report)
    print(json.dumps({'bounded_profile_status': report['bounded_profile_status'], 'release_status': report['release_status']}))
    return 1 if args.require_release or report['bounded_profile_status'] != 'passed' else 0

if __name__ == '__main__':
    raise SystemExit(main())
