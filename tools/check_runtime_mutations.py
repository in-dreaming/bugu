#!/usr/bin/env python3
"""Prove TASK-025 regression gates reject two deliberate runtime defects.

Only temporary source copies are mutated. Compiler failures, timeouts and missing
assertions are errors, not successful negative controls. No dependencies fetched.
"""
from pathlib import Path
import argparse
import shutil
import subprocess
import tempfile
import os
import hashlib
import json
import re
import tomllib


def native_codec_args(repo):
    """Use exactly the shipping fragment inventory and verified upstream pins."""
    pins = tomllib.loads((repo / 'third_party_adapters/opus/PINS.toml').read_text())
    fragment = (repo / pins['source_manifest']).read_text()
    records = re.findall(r'\.file = "(third_party/(opus|ogg)/[^"]+)", \.flags = \.\{([^}]+)\}', fragment)
    sources = {'opus': [], 'ogg': []}
    for filename, library, raw_flags in records:
        flags = json.loads('[' + raw_flags.rstrip().removesuffix(',') + ']')
        if flags != pins[library]['flags']:
            raise RuntimeError(f'Codec flags differ from pinned profile: {filename}')
        sources[library].append(str(repo / filename))
    if len(sources['opus']) != 129 or len(sources['ogg']) != 2:
        raise RuntimeError('Unexpected codec source inventory')
    args = []
    for library in ('opus', 'ogg'):
        pin = pins[library]
        head = subprocess.check_output(['git', '-C', str(repo / pin['path']), 'rev-parse', 'HEAD'], text=True).strip()
        if head != pin['commit'] or hashlib.sha256((repo / pin['license_file']).read_bytes()).hexdigest() != pin['license_sha256']:
            raise RuntimeError(f'Codec pin/license mismatch: {library}')
        dirty = subprocess.check_output(['git', '-C', str(repo / pin['path']), 'status', '--porcelain', '--untracked-files=no'], text=True)
        if dirty.strip():
            raise RuntimeError(f'Pinned codec tracked source is modified: {library}')
        args += ['-cflags'] + pin['flags'] + ['--'] + sources[library]
    for include in ('third_party_adapters/opus/include', 'third_party/ogg/include', 'third_party/opus/include', 'third_party/opus', 'third_party/opus/celt', 'third_party/opus/silk', 'third_party/opus/silk/fixed'):
        args += ['-I', str(repo / include)]
    return args


def production_graph(repo, root, test_root):
    """Compile only the explicit runtime test root, never bank robustness tests."""
    modules = [
        ('root', test_root, ('music', 'sme-scheduler', 'sme-channels', 'sme-streaming')),
        ('music', root / 'src/music/api.zig', ('sme-trace', 'sme-clock', 'sme-logic', 'sme-selector', 'sme-director')),
        ('sme-scheduler', root / 'src/music/scheduler.zig', ('music', 'sme-trace')),
        ('sme-trace', root / 'src/music/trace.zig', ('music',)),
        ('sme-channels', root / 'src/mixer/channel_layout.zig', ()),
        ('sme-bank', root / 'src/assets/music_bank.zig', ('music', 'sme-channels')),
        ('sme-clock', root / 'src/music/clock.zig', ('sme-bank',)),
        ('sme-logic', root / 'src/music/logic.zig', ('sme-bank', 'sme-trace')),
        ('sme-selector', root / 'src/music/selector.zig', ('sme-bank', 'sme-logic', 'sme-trace')),
        ('sme-director', root / 'src/music/director.zig', ('music', 'sme-bank', 'sme-logic', 'sme-selector', 'sme-trace', 'sme-clock')),
        ('sme-streaming', root / 'src/streaming/root.zig', ('sme-opus', 'sme-bank', 'sme-stream-index', 'sme-trace')),
        ('sme-stream-index', repo / 'tools/sme_compiler/stream_index.zig', ('sme-bank', 'sme-opus')),
        ('sme-opus', repo / 'third_party_adapters/opus/root.zig', ('sme-bank',)),
    ]
    args = ['-lc']
    for name, source, dependencies in modules:
        if name == 'sme-opus':
            args += native_codec_args(repo)
        for dependency in dependencies:
            args += ['--dep', dependency]
        args += [f'-M{name}={source}']
    return args


def accepted_test_run(output, returncode, target, mutated):
    """Require the exact Zig 0.16 named assertion and complete two-test result."""
    output = output.replace('\r\n', '\n')
    wrapper = '1/2 mutation_test.test_0...OK\n'
    target_prefix = '2/2 runtime.runtime.test.' + target + '...'
    rows = re.findall(r'^(\d+)/(\d+) (.*?)\.\.\.', output, re.M)
    if rows != [('1', '2', 'mutation_test.test_0'), ('2', '2', 'runtime.runtime.test.' + target)]:
        return False
    if not output.startswith(wrapper + target_prefix):
        return False
    if not mutated:
        return returncode == 0 and output.strip() == (wrapper + target_prefix + 'OK\nAll 2 tests passed.').strip()
    if returncode != 1:
        return False
    body = output[len(wrapper + target_prefix):]
    if not re.match(r'(?:expected[^\n]*\n)?FAIL \(TestExpectedEqual\)\n', body):
        return False
    if len(re.findall(r'^FAIL \(TestExpectedEqual\)$', body, re.M)) != 1:
        return False
    if len(re.findall(r'^1 passed; 0 skipped; 1 failed\.$', body, re.M)) != 1:
        return False
    summaries = re.findall(r'^(?:All \d+ tests passed\.|\d+ passed; \d+ skipped; \d+ failed\.)$', body, re.M)
    if summaries != ['1 passed; 0 skipped; 1 failed.']:
        return False
    # Compilation is a separate successful operation; direct binary output
    # must terminate in the sole expected runtime result, without diagnostics.
    return body.rstrip().endswith('1 passed; 0 skipped; 1 failed.') and not any(
        re.search(r'\berror:', line) for line in output.splitlines()
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zig', default='zig')
    parser.add_argument('--timeout', type=int, default=1800, help='Per compile/run timeout; timeout is always an error')
    parser.add_argument('--run-timeout', type=int, default=120, help='Per emitted test binary timeout; timeout is always an error')
    args = parser.parse_args()
    repo = Path(__file__).resolve().parents[1]
    cases = [
        ('ordering', 'TASK-025 forced reserve inversion',
         'TASK-025 forced reserve inversion drains accepted commands',
         'if (cell.value.sequence != expected) continue;',
         'if (cell.value.sequence != expected) return null;'),
        ('exactly-once', 'TASK-025 short one-shot',
         'TASK-025 short one-shot renders once without control tick',
         'if (voice.active and !self.mixer.isVoiceActive(voice.handle))',
         'if (false and voice.active and !self.mixer.isVoiceActive(voice.handle))'),
    ]
    artifacts = repo / 'zig-out' / 'sme-validation' / 'TASK-025'
    artifacts.mkdir(parents=True, exist_ok=True)
    for name, test_filter, test_name, original, broken in cases:
        with tempfile.TemporaryDirectory(prefix='mutation-', dir=artifacts) as directory:
            root = Path(directory)
            shutil.copytree(repo / 'src', root / 'src')
            runtime = root / 'src' / 'runtime' / 'runtime.zig'
            source = runtime.read_text(encoding='utf-8')
            if source.count(original) != 1:
                raise SystemExit(f'{name}: expected exactly one mutation site')
            test_root = root / 'src' / 'mutation_test.zig'
            test_root.write_text('test { _ = @import("runtime/runtime.zig"); }\n', encoding='utf-8')
            executable = root / ('mutation-test.exe' if os.name == 'nt' else 'mutation-test')
            command = [args.zig, 'test', '-j2', '--test-filter', test_filter,
                       '--test-no-exec', '-femit-bin=' + str(executable)] + production_graph(repo, root, test_root)
            (artifacts / f'{name}-command.json').write_text(json.dumps(command, indent=2) + '\n')
            for suffix, mutated in [('positive', False), ('negative', True)]:
                if mutated:
                    runtime.write_text(source.replace(original, broken), encoding='utf-8')
                executable.unlink(missing_ok=True)
                compiled = subprocess.run(command, cwd=repo, capture_output=True, text=True, timeout=args.timeout)
                (artifacts / f'{name}-{suffix}-compile.log').write_text(compiled.stdout + compiled.stderr + f'\nEXIT={compiled.returncode}\n')
                if compiled.returncode != 0 or not executable.is_file():
                    raise SystemExit(f'{name}/{suffix}: compiler failed; this is never a mutation kill\n{compiled.stdout}{compiled.stderr}')
                result = subprocess.run([str(executable)], cwd=repo, capture_output=True, text=True, timeout=args.run_timeout)
                output = result.stdout + result.stderr
                (artifacts / f'{name}-{suffix}.log').write_text(output + f'\nEXIT={result.returncode}\n')
                if not accepted_test_run(output, result.returncode, test_name, mutated):
                    raise SystemExit(f'{name}/{suffix}: expected named runtime test result was not established\n{output}')
            print(f'{name}: intact test passed; deliberate mutation failed expected assertion')
    print('Both runtime negative controls passed; original source tree unchanged.')


if __name__ == '__main__':
    main()
