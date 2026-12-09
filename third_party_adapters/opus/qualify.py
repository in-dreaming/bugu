#!/usr/bin/env python3
"""Compile all codec tests without executing them, including foreign targets.
Native execution belongs to `zig build sme-codec-test`. This is build tooling;
all production codec/container algorithms remain Zig and pinned upstream C.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tomllib


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zig', default='zig')
    parser.add_argument('--target', required=True)
    parser.add_argument('--out', default='zig-out/sme-validation/TASK-010')
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    os.chdir(root)
    output = Path(args.out)
    output.mkdir(parents=True, exist_ok=True)
    pins = tomllib.loads(Path('third_party_adapters/opus/PINS.toml').read_text())
    for name in ('ogg', 'opus'):
        dependency = pins[name]
        actual = subprocess.check_output(['git', '-C', dependency['path'], 'rev-parse', 'HEAD'], text=True).strip()
        if actual != dependency['commit']:
            raise RuntimeError(f'{name} checkout does not match PINS.toml')
        if hashlib.sha256(Path(dependency['license_file']).read_bytes()).hexdigest() != dependency['license_sha256']:
            raise RuntimeError(f'{name} COPYING does not match PINS.toml')
    fragment = Path('build_support/sme_tasks/task-010.zon').read_text()
    records = re.findall(r'\.file = "(third_party/(opus|ogg)/[^"]+)", \.flags = \.\{([^}]+)\}', fragment)
    sources = {'ogg': [], 'opus': []}
    for filename, library, raw_flags in records:
        # Each ZON flags list is a list of quoted strings, also valid JSON.
        flags = json.loads('[' + raw_flags.rstrip().removesuffix(',') + ']')
        if flags != pins[library]['flags']:
            raise RuntimeError(f'Build flags do not match PINS.toml: {filename}')
        sources[library].append(filename)
    if len(sources['ogg']) != 2 or len(sources['opus']) != 129:
        raise RuntimeError('Unexpected pinned codec source inventory')
    target = ['-target', args.target, '-ODebug']
    command = ['-lc'] + target + ['--dep', 'sme-opus', '--dep', 'sme-opus-fixtures', '-Mroot=tests/sme/opus_adapter_test.zig']
    command += target
    for name in ('opus', 'ogg'):
        command += ['-cflags'] + pins[name]['flags'] + ['--'] + sources[name]
    for include in ('third_party_adapters/opus/include', 'third_party/ogg/include', 'third_party/opus/include', 'third_party/opus', 'third_party/opus/celt', 'third_party/opus/silk', 'third_party/opus/silk/fixed'):
        command += ['-I', include]
    command += ['--dep', 'sme-bank', '-Msme-opus=third_party_adapters/opus/root.zig']
    command += target + ['--dep', 'music', '--dep', 'sme-channels', '-Msme-bank=src/assets/music_bank.zig']
    command += target + ['-Msme-channels=src/mixer/channel_layout.zig']
    command += target + ['-Mmusic=src/music/api.zig']
    command += target + ['-Msme-opus-fixtures=tests/fixtures/sme/opus/fixture.zig']
    extension = '.exe' if 'windows' in args.target else ''
    executable = output / (args.target + '-codec-test' + extension)
    command += ['--test-no-exec', '-femit-bin=' + str(executable), '--cache-dir', str(output / 'cross-cache')]
    (output / (args.target + '-compile-args.json')).write_text(json.dumps(command, indent=2) + '\n')
    print(f'Pinned codec sources verified; compiling {args.target} with --test-no-exec', flush=True)
    subprocess.run([args.zig, 'test'] + command, check=True)
    print(f'Built {executable}; NOT EXECUTED. Native cross-platform PCM/encoded equality is not established.', flush=True)


if __name__ == '__main__':
    main()
