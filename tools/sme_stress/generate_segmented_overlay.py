#!/usr/bin/env python3
"""Materialize a pinned diagnostic COPY; never edit production runtime files.

No build/run/network. Inputs are the owner's complete tracked/vendor inventory.
All generated runtime edits are fixed unique insertions, retained as full diffs.
"""
from pathlib import Path
import difflib
import hashlib
import json
import os

PINNED = {
    'src/device/device.zig': 'be6d9f07f68062a9c1be4cc2ce059e8a1ef8a810c2c429ff18ca152fb32f85c0',
    'src/music/stress_profiling.zig': 'b9dfc016fa1dc1ce5dd80291647e2aba36fd1a6c9cd74537c2dc93da975cad30',
    'build_support/sme_tasks/task-022.zon': '1e67337578b9f4000e72d30a3cff60bbc9c3b1c63666f38ea8c91e4027b2b7df',
}
OPTIONS = 'tools/sme_stress/segmented_options.zig'
REGISTRATION = 'build_support/sme_tasks/task-999.zon'
PROBE = 'tools/sme_stress/segmented_cost_probe.zig'
OBSERVER = 'tools/sme_stress/segmented_observer.zig'

def require(value, message):
    if not value:
        raise ValueError(message)

def identity(path):
    require(path.is_file() and not path.is_symlink(), 'ordinary source file required')
    data = path.read_bytes()
    return {'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}

def once(text, old, new):
    require(text.count(old) == 1, 'exactly one reviewed insertion point required')
    return text.replace(old, new, 1)

def rewritten(name, data):
    require(hashlib.sha256(data).hexdigest() == PINNED[name], 'pinned production/build source changed: ' + name)
    text = data.decode('utf-8')
    if name == 'src/music/stress_profiling.zig':
        text = once(text, 'const std = @import("std");', 'const segmented = @import("sme-segmented-observer");\nconst std = @import("std");')
        text = once(text, '        if (end_ns <= value.nanos) {', '        if (self.scope == .render) segmented.profileEnd(end_ns);\n        if (end_ns <= value.nanos) {')
        text = once(text, '        self.head.store(head + 1, .release);\n    }', '        self.head.store(head + 1, .release);\n        if (self.scope == .render) segmented.mark(.profile_published);\n    }')
    elif name == 'src/device/device.zig':
        text = once(text, 'const std = @import("std");', 'const segmented = @import("sme-segmented-observer");\nconst std = @import("std");')
        text = once(text, '        self.submitted_frames += frame_count;\n        self.epoch_submitted_frames += frame_count;\n        self.publishAccounting();', '        self.submitted_frames += frame_count;\n        self.epoch_submitted_frames += frame_count;\n        segmented.mark(.accounting_before);\n        self.publishAccounting();\n        segmented.mark(.accounting_after);')
        text = once(text, '            done += frames;\n        }\n        witness_failure = .none;', '            done += frames;\n        }\n        segmented.mark(.conversion_done);\n        witness_failure = .none;')
    else:
        text = once(text, '.root_source_file = "tools/sme_stress/cost_probe.zig",', '.root_source_file = "tools/sme_stress/segmented_cost_probe.zig",')
        text = once(text, '.imports = .{ .{ .name = "bugu_audio", .module = "bugu_audio" }, .{ .name = "sme-early-bank-fixture", .module = "sme-early-bank-fixture" } },', '.imports = .{ .{ .name = "bugu_audio", .module = "bugu_audio" }, .{ .name = "sme-early-bank-fixture", .module = "sme-early-bank-fixture" }, .{ .name = "sme-segmented-observer", .module = "sme-segmented-observer" } },')
    return text.encode()

REGISTRY_BYTES = b'''// Diagnostic COPY ONLY; no public production registration.
.{
    .schema_version = 1,
    .task_id = "TASK-999",
    .modules = .{
        .{ .name = "sme-segmented-options", .root_source_file = "tools/sme_stress/segmented_options.zig" },
        .{ .name = "sme-segmented-observer", .root_source_file = "tools/sme_stress/segmented_observer.zig", .imports = .{
            .{ .name = "sme-segmented-options", .module = "sme-segmented-options" },
        } },
    },
    .music_imports = .{ .{ .name = "sme-segmented-observer", .module = "sme-segmented-observer" } },
    .audio_imports = .{ .{ .name = "sme-segmented-observer", .module = "sme-segmented-observer" } },
}
'''

def inventory(root):
    result = {}
    for p in sorted(root.rglob('*')):
        require(not p.is_symlink(), 'symlink in diagnostic closure')
        if p.is_file():
            result[str(p.relative_to(root))] = identity(p)
    return result

def generate(source, destination, source_inventory, enabled):
    source, destination = Path(source).resolve(), Path(destination)
    require(type(enabled) is bool and not destination.exists(), 'fresh exclusive diagnostic destination')
    require(PROBE in source_inventory and OBSERVER in source_inventory, 'reviewed harness/observer missing')
    require(not (source / OPTIONS).exists() and not (source / REGISTRATION).exists(), 'generated paths must not exist in production checkout')
    require(len(source_inventory) <= 20000 and sum(v['bytes'] for v in source_inventory.values()) <= 512 * 1024**2, 'bounded source COPY inventory')
    destination.mkdir(parents=True)
    changes = []
    for name, fact in sorted(source_inventory.items()):
        rel = Path(name)
        require(not rel.is_absolute() and '..' not in rel.parts and '.git' not in rel.parts, 'safe ordinary closure input')
        p = source / rel
        require(identity(p) == fact, 'source identity mismatch before copy')
        for parent in p.parents:
            if parent == source:
                break
            require(not parent.is_symlink(), 'symlink ancestor in source')
        original = p.read_bytes()
        data = rewritten(name, original) if name in PINNED else original
        out = destination / rel
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_bytes(data)
        out.chmod(0o755 if os.access(p, os.X_OK) else 0o644)
        if data != original:
            changes.append(''.join(difflib.unified_diff(original.decode().splitlines(True), data.decode().splitlines(True), fromfile='production/' + name, tofile='diagnostic/' + name)))
    (destination / OPTIONS).write_text('pub const enabled: bool = ' + ('true' if enabled else 'false') + ';\n')
    (destination / REGISTRATION).write_bytes(REGISTRY_BYTES)
    actual = inventory(destination)
    require(set(actual) == set(source_inventory) | {OPTIONS, REGISTRATION}, 'exact copy closure names')
    for name, fact in source_inventory.items():
        if name not in PINNED:
            require(actual[name] == fact, 'noninstrumented source changed')
    require(len(changes) == 3, 'exact two runtime copies and one target registration changed')
    return {'enabled': enabled, 'files': actual, 'generated_diff': ''.join(changes),
            'production_edits': [], 'instrumented_production_copies': sorted(set(PINNED) - {'build_support/sme_tasks/task-022.zon'}),
            'build_registration_copy': 'build_support/sme_tasks/task-022.zon',
            'added_files': [OPTIONS, REGISTRATION], 'file_count': len(actual),
            'total_bytes': sum(v['bytes'] for v in actual.values())}

def verify(root, facts):
    require(inventory(Path(root)) == facts, 'diagnostic source COPY changed')
