#!/usr/bin/env python3
"""Export a pinned, offline-buildable runtime-source package; not full release."""
from pathlib import Path
import argparse
import hashlib
import json
import re
import subprocess
import tempfile
import os
import shutil
import importlib.util

_spec = importlib.util.spec_from_file_location("sme_bounded_validation", Path(__file__).with_name("validate.py"))
bounded = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bounded)

ROOTS = {'build.zig','build.zig.zon','src','bin','schemas','examples','docs','licenses','manifest.json'}

def git(root,*args):
    return subprocess.check_output(['git','-C',str(root),*args])

def entries(source,field):
    # Current registered ZON uses string literals and .{} aggregates. Strip
    # line comments outside strings before locating a field; nested arrays are
    # retained exactly so native flags and registered imports are not invented.
    clean=[];i=0;quoted=False;escaped=False
    while i<len(source):
        c=source[i]
        if quoted:
            clean.append(c)
            if escaped:escaped=False
            elif c=='\\':escaped=True
            elif c=='"':quoted=False
        elif c=='"':quoted=True;clean.append(c)
        elif source[i:i+2]=='//':
            i=source.find('\n',i)
            if i<0:break
            clean.append('\n')
        elif source[i:i+2]=='/*':raise ValueError('unsupported block comment in registered ZON')
        else:clean.append(c)
        i+=1
    source=''.join(clean)
    match=re.search(r'\.'+field+r'\s*=\s*\.\{',source)
    if not match:return []
    i=match.end();start=i;depth=0;quoted=False;escaped=False;result=[]
    while i<len(source):
        c=source[i]
        if quoted:
            if escaped:escaped=False
            elif c=='\\':escaped=True
            elif c=='"':quoted=False
        elif c=='"':quoted=True
        elif c=='{':depth+=1
        elif c=='}':
            if depth==0:
                if source[start:i].strip():result.append(source[start:i].strip().rstrip(','))
                return result
            depth-=1
        elif c==',' and depth==0:
            if source[start:i].strip():result.append(source[start:i].strip())
            start=i+1
        i+=1
    raise ValueError('unterminated registered ZON field')

def name(entry):return re.search(r'\.name\s*=\s*"([^"]+)"',entry).group(1)
def rewrite(text):
    for a,b in [('third_party_adapters/','src/adapters/'),('third_party/','src/vendor/'),('tools/sme_compiler/','src/compiler/'),('build_support/','src/build_support/')]:text=text.replace(a,b)
    return text

def write(root,path,data):
    target=root/path;target.parent.mkdir(parents=True,exist_ok=True);target.write_bytes(data if isinstance(data,bytes) else data.encode())

def verify(root):
    manifest=json.loads((root/'manifest.json').read_text())
    if manifest.get('schema_version')!=1 or manifest.get('profile')!='runtime-source-preview':raise ValueError('unsupported package manifest')
    if {p.name for p in root.iterdir()} != ROOTS:raise ValueError('wrong package root layout')
    if any(p.is_symlink() for p in root.rglob('*')):raise ValueError('package symlinks forbidden')
    actual={p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file() and p != root/'manifest.json'}
    expected={e['path'] for e in manifest['files']}
    if actual!=expected or len(expected)!=len(manifest['files']):raise ValueError('missing or extra package file')
    for e in manifest['files']:
        p=root/e['path']
        if p.is_symlink() or not p.resolve().is_relative_to(root.resolve()):raise ValueError('unsafe package path')
        b=p.read_bytes()
        if len(b)!=e['bytes'] or hashlib.sha256(b).hexdigest()!=e['sha256']:raise ValueError('package integrity mismatch')
    return manifest

def source_snapshot(root, commit):
    # Read source bytes from the immutable commit, not untracked glob entries or
    # working-tree symlink targets. Clean status is attribution, not a sandbox.
    tree = {}
    for entry in git(root, 'ls-tree', '-rz', '--full-tree', commit).split(b'\0'):
        if not entry: continue
        meta, path = entry.split(b'\t', 1)
        mode, kind, blob = meta.decode().split()
        tree[path.decode()] = (mode, kind, blob)
    tracked = sorted(tree)
    def read_source(path):
        mode, kind, blob = tree[path]
        if kind != 'blob' or mode not in {'100644', '100755'}:
            raise ValueError('source must be a regular tracked blob')
        return git(root, 'cat-file', 'blob', blob)
    return tracked, read_source

SCENE_HOST_SOURCE = 'examples/sme/shared/scene_script_host.zig'
SCENE_MAIN_SOURCE = 'examples/sme/owned_scene_cycle_demo.zig'
SCENE_IMPORT_OLD = b'@import("sme-scene-script-host")'
SCENE_IMPORT_NEW = b'@import("bugu_scene_script")'
SCENE_MODULE_BUILD = '\n const scene = b.addModule("bugu_scene_script", .{ .root_source_file=b.path("src/scene_script_host.zig"), .target=target, .optimize=optimize });\n scene.addImport("bugu_audio", audio);\n'

SCENE_BUNDLE_SOURCE = 'examples/sme/shared/scene_bundle.zig'
SCENE_RUNNER_SOURCE = 'examples/sme/shared/scene_bundle_runner.zig'
SCENE_PROJECT_SOURCE = 'examples/sme/scene_project_consumer.zig'
SCENE_PUBLIC_ALIASES = {
    b'sme-scene-script-host': b'bugu_scene_script',
    b'sme-scene-bundle': b'bugu_scene_bundle',
    b'sme-scene-bundle-runner': b'bugu_scene_runner',
}
SCENE_BUNDLE_MODULE_BUILD = '''
 const bundle = b.addModule("bugu_scene_bundle", .{ .root_source_file=b.path("src/scene_bundle.zig"), .target=target, .optimize=optimize });
 bundle.addImport("bugu_audio", audio);
 bundle.addImport("bugu_scene_script", scene);
 const runner = b.addModule("bugu_scene_runner", .{ .root_source_file=b.path("src/scene_bundle_runner.zig"), .target=target, .optimize=optimize });
 runner.addImport("bugu_audio", audio);
 runner.addImport("bugu_scene_script", scene);
 runner.addImport("bugu_scene_bundle", bundle);
'''


def public_scene_source(data, allowed):
    """Only explicit module aliases; never copy an undeclared source closure."""
    matches = list(re.finditer(rb'@import\("([^"\n]+)"\)', data))
    if len(matches) != data.count(b'@import'):
        raise ValueError('scene imports must be canonical literal module names')
    imports = [m.group(1) for m in matches]
    if not imports or not set(imports).issubset(allowed):
        raise ValueError('scene source has an unexported import')
    if b'@embedFile' in data or b'@cImport' in data:
        raise ValueError('scene source has an undeclared external input')
    for old, new in SCENE_PUBLIC_ALIASES.items():
        data = data.replace(b'@import("' + old + b'")', b'@import("' + new + b'")')
    return data


def scene_project_sources(read_source, include_consumer=True):
    specs = (
        (SCENE_HOST_SOURCE, 'src/scene_script_host.zig', {b'std', b'bugu_audio'}),
        (SCENE_BUNDLE_SOURCE, 'src/scene_bundle.zig', {b'std', b'bugu_audio', b'sme-scene-script-host'}),
        (SCENE_RUNNER_SOURCE, 'src/scene_bundle_runner.zig', {b'std', b'builtin', b'bugu_audio', b'sme-scene-script-host', b'sme-scene-bundle'}),
        (SCENE_PROJECT_SOURCE, 'examples/scene-project/main.zig', {b'std', b'bugu_audio', *SCENE_PUBLIC_ALIASES}),
    )
    result = []
    for source, destination, allowed in specs if include_consumer else specs[:-1]:
        original = read_source(source)
        result.append((source, destination, original, public_scene_source(original, allowed)))
    return result


def export_scene_project(out, read_source):
    # Complete immutable-input validation before creating any feature file.
    sources = scene_project_sources(read_source)
    for _, destination, _, exported in sources:
        write(out, destination, exported)
    write(out, 'examples/scene-project/build.zig', '''const std = @import("std");
pub fn build(b: *std.Build) void {
 const target = b.standardTargetOptions(.{});
 const optimize = b.standardOptimizeOption(.{});
 const package = b.dependency("bugu", .{ .target=target, .optimize=optimize });
 const root = b.createModule(.{ .root_source_file=b.path("main.zig"), .target=target, .optimize=optimize });
 root.addImport("bugu_audio", package.module("bugu_audio"));
 root.addImport("bugu_scene_script", package.module("bugu_scene_script"));
 root.addImport("bugu_scene_bundle", package.module("bugu_scene_bundle"));
 root.addImport("bugu_scene_runner", package.module("bugu_scene_runner"));
 const exe = b.addExecutable(.{ .name="scene-project", .root_module=root, .use_llvm=true });
 b.installArtifact(exe);
}
''')
    write(out, 'examples/scene-project/build.zig.zon', '''.{ .name=.bugu_consumer_preview, .fingerprint=0x828e610c7bb95eac,
 .version="0.0.0", .minimum_zig_version="0.16.0",
 .dependencies=.{ .bugu=.{ .path="../.." } },
 .paths=.{ "build.zig", "build.zig.zon", "main.zig", "README.md" } }
''')
    write(out, 'examples/scene-project/README.md', '''# User-authored bounded scene consumer

Copy this example to a separate application directory outside the verified
package and change the relative bugu dependency path (e.g. ../package).
Do not build inside or modify the verified package. Use explicit external
--cache-dir, --global-cache-dir and --prefix paths with Zig 0.16.0.

Prepare a scene bundle using the product author's build-scene command; this
runtime source package does not include the author compiler or source assets.
The bundle has bank.smebank, scene-script.json and manifest.json, with strict
version, byte-size, hash and actual bank-name bindings. Inspect is a static
check, not runtime admission. Run the consumer with the bundle and a fresh
output directory outside it. The consumer never executes a shell or downloads
assets. Source export itself never executes the consumer.

Supported: four named states in the authored cycle, four streams per state,
16 authored sources, at most eight active, two cycles, 125 ms linear fades,
48 kHz stereo and 256-frame quanta. Labels and bank names come from the bundle,
not fixture names. Real receipts and subsequent settled observations remain
distinct; executed is not a per-action resource-retired event.

No arbitrary graphs, SFX, pause, gain, reload, replay, devices, GUI, network
runtime or general real-time/product-release qualification is claimed.
''')
    return {'modules': ['bugu_scene_script', 'bugu_scene_bundle', 'bugu_scene_runner'],
            'sources': [{'source': s, 'destination': d,
                         'source_sha256': hashlib.sha256(a).hexdigest(),
                         'export_sha256': hashlib.sha256(b).hexdigest()}
                        for s, d, a, b in sources],
            'transformation': 'explicit module aliases only', 'executes': False}


def export_scene_cycle(out, read_source):
    # The sole allowed semantic-source adaptation is the public module alias.
    # Read and validate all required committed inputs before writing the feature.
    shared = scene_project_sources(read_source, include_consumer=False)
    host = shared[0][2]
    main = read_source(SCENE_MAIN_SOURCE)
    required = {b'std', b'bugu_audio', b'sme-scene-bundle', b'sme-scene-bundle-runner'}
    exported_main = public_scene_source(main, required)
    if set(re.findall(rb'@import\("([^"\n]+)"\)', main)) != required:
        raise ValueError('scene fixture wrapper import contract differs')
    assets = {filename: read_source('examples/sme/owned-scene-cycle-v1/' + filename)
              for filename in ('scene-script-v1.json', 'schema-v1.json')}
    for _, destination, _, exported in shared:
        write(out, destination, exported)
    write(out, 'examples/scene-cycle/main.zig', exported_main)
    for filename, data in assets.items():
        write(out, 'examples/scene-cycle/' + filename, data)
    write(out, 'examples/scene-cycle/build.zig', '''const std = @import("std");
pub fn build(b: *std.Build) void {
 const target = b.standardTargetOptions(.{});
 const optimize = b.standardOptimizeOption(.{});
 const package = b.dependency("bugu", .{ .target=target, .optimize=optimize });
 const root = b.createModule(.{ .root_source_file=b.path("main.zig"), .target=target, .optimize=optimize });
 root.addImport("bugu_audio", package.module("bugu_audio"));
 root.addImport("bugu_scene_bundle", package.module("bugu_scene_bundle"));
 root.addImport("bugu_scene_runner", package.module("bugu_scene_runner"));
 const exe = b.addExecutable(.{ .name="scene-cycle", .root_module=root, .use_llvm=true });
 b.installArtifact(exe);
}
''')
    # Relative to this nested example, never to the source checkout or host.
    write(out, 'examples/scene-cycle/build.zig.zon', '''.{ .name=.bugu_consumer_preview, .fingerprint=0x828e610c7bb95eac,
 .version="0.0.0", .minimum_zig_version="0.16.0",
 .dependencies=.{ .bugu=.{ .path="../.." } },
 .paths=.{ "build.zig", "build.zig.zon", "main.zig", "scene-script-v1.json", "schema-v1.json", "README.md" } }
''')
    write(out, 'examples/scene-cycle/README.md', '''# Standalone offline scene-cycle consumer

First copy this entire example to an external application directory, outside the
verified package. Change only the relative `.dependencies.bugu.path` to point to
the exported package (for sibling directories `app` and `package`, use
`../package`). Do not build inside or modify the verified package.

From that external `app` directory, build with Zig 0.16.0 and explicit external
cache and install paths (all paths below remain outside the package):
`zig build -Doptimize=Debug -j1 --cache-dir ../scene-local-cache --global-cache-dir ../scene-global-cache --prefix ../scene-install`.
Then run `../scene-install/bin/scene-cycle --bank <compiled-scene-bank> --script scene-script-v1.json --output-dir <fresh-directory-outside-package>`.
The bank is an external compiled persistent four-state scene-cycle bank with its
16 source payloads; this source package neither compiles nor downloads that bank.
Use the matching authored explore/tension/combat/dialogue content, not a generic
music bank. The output directory must not already exist. No physical device or
network runtime is used; the consumer writes WAV and receipt/report artifacts.

The versioned external script executes start, eight explicit state requests (two
cycles), and stop on one owner/bank. Each edge uses four-to-four 125 ms linear
crossfade at 48 kHz and 256-frame rendering, waiting for real retirement before
the next edge. The reusable `bugu_scene_script` module validates scripts and
records actual receipts; it does not pump workers or bypass runtime admission.
This does not add SFX, pause, gain, ducking, reload, replay, arbitrary graphs,
real-time/platform qualification, or full-product release qualification.

`main.zig` is the fixture adapter over the shared public runner; only explicit
module aliases change during export. Its exact source identity is recorded. Manifest provenance
records both identities. The package root exports only opt-in scene support;
legacy profiles retain their previous behavior. Execution approval and bounded
supervision are separate from source export/build; exporting does not run it.
''')
    return {'module': 'bugu_scene_script', 'host_source': SCENE_HOST_SOURCE,
            'host_sha256': hashlib.sha256(host).hexdigest(),
            'consumer_source': SCENE_MAIN_SOURCE,
            'consumer_source_sha256': hashlib.sha256(main).hexdigest(),
            'consumer_export_sha256': hashlib.sha256(exported_main).hexdigest(),
            'shared_sources': [{'source':a,'destination':b,'source_sha256':hashlib.sha256(c).hexdigest(),'export_sha256':hashlib.sha256(d).hexdigest()} for a,b,c,d in shared],
            'transformation': 'explicit module aliases only'}


def export(root,out,owned_stream_stage=False,owned_scene_cycle=False,scene_project=False):
    if owned_scene_cycle and scene_project:raise ValueError('choose one scene source profile')
    if out.exists():raise ValueError('output already exists; never overwrite a package')
    if git(root,'status','--porcelain','--untracked-files=no').strip():raise ValueError('tracked source must be clean')
    commit=git(root,'rev-parse','HEAD').decode().strip()
    tracked, read_source = source_snapshot(root, commit)
    fragments={Path(p).name:read_source(p).decode() for p in tracked if p.startswith('build_support/sme_tasks/') and p.endswith('.zon')}
    modules={};deps={'bugu_audio':{'music'},'music':set()}
    for source in fragments.values():
        for e in entries(source,'modules'):
            n=name(e)
            if n in modules:raise ValueError('duplicate registered module')
            modules[n]=e;deps[n]=set(re.findall(r'\.module\s*=\s*"([^"]+)"',e))
        for field,owner in [('audio_imports','bugu_audio'),('music_imports','music')]:deps[owner].update(re.findall(r'\.module\s*=\s*"([^"]+)"',' '.join(entries(source,field))))
    closure=set();pending=['bugu_audio']
    while pending:
        n=pending.pop()
        if n in closure:continue
        if n not in deps:raise ValueError('unresolved registered module')
        closure.add(n);pending.extend(deps[n])
    # Copy only tracked runtime/adapter source; never caches, logs or fixtures.
    for p in tracked:
        if p.startswith('src/') or p.startswith(('third_party_adapters/miniaudio/','third_party_adapters/opus/')):
            write(out,rewrite(p),read_source(p))
    write(out,'src/compiler/stream_index.zig',read_source('tools/sme_compiler/stream_index.zig'))
    write(out,'src/build_support/sme_steps.zig',rewrite(read_source('build_support/sme_steps.zig').decode()))
    for filename,source in fragments.items():
        retained=[e for e in entries(source,'modules') if name(e) in closure]
        fields={k:entries(source,k) for k in ['audio_imports','music_imports','audio_native']}
        if not retained and not any(fields.values()):continue
        text='.{ .schema_version = 1, .task_id = "'+filename.removesuffix('.zon').upper()+'",\n.modules = .{'+','.join(retained)+'},\n'
        for field,items in fields.items():
            if items:text+='.'+field+' = .{'+','.join(items)+'},\n'
        write(out,'src/build_support/sme_tasks/'+filename,rewrite(text+'}\n'))
    pins=[]
    for dep in ['miniaudio','ogg','opus']:
        base=root/'third_party'/dep
        row=git(root,'ls-tree',commit,'third_party/'+dep).decode().split();pin=row[2]
        if git(base,'rev-parse','HEAD').decode().strip()!=pin:raise ValueError('dependency pin differs')
        licenses=[];count=0
        for line in git(base,'ls-tree','-r',pin).decode().splitlines():
            meta,p=line.split('\t',1);mode,kind,blob=meta.split()
            license_file=Path(p).name.lower() in {'license','license.txt','copying','copying.txt','authors'}
            if not (Path(p).suffix in {'.c','.h','.S','.s','.inc'} or license_file):continue
            if kind!='blob' or mode not in {'100644','100755'}:raise ValueError('unsupported dependency entry')
            data=git(base,'cat-file','blob',blob)
            write(out,'src/vendor/'+dep+'/'+p,data);count+=1
            if license_file:
                dest='licenses/'+dep+'/'+p;write(out,dest,data);licenses.append(dest)
        if not licenses:raise ValueError('dependency license unavailable')
        pins.append({'name':dep,'commit':pin,'selected_files':count,'licenses':licenses})
    write(out,'licenses/bugu-LICENSE',read_source('LICENSE'))
    original=read_source('build.zig').decode();a=original.index('fn addMiniaudio(');b=original.index('\nfn ',a+4)
    native=rewrite(original[a:b])
    build='''const std = @import("std");
pub fn build(b: *std.Build) void {
 const target = b.standardTargetOptions(.{});
 const optimize = b.standardOptimizeOption(.{});
 const audio = b.addModule("bugu_audio", .{ .root_source_file=b.path("src/bugu_audio.zig"), .target=target, .optimize=optimize });
 addMiniaudio(audio,target.result);
 @import("src/build_support/sme_steps.zig").configureMusicModule(b,target,optimize,audio);
 const lib=b.addLibrary(.{.name="bugu_audio",.linkage=.static,.root_module=audio,.use_llvm=true});
 b.installArtifact(lib);
}
'''+native
    if owned_scene_cycle or scene_project:
        build=build.replace(' const lib=b.addLibrary', SCENE_MODULE_BUILD+' const lib=b.addLibrary', 1)
    if owned_scene_cycle or scene_project:
        build=build.replace(' const lib=b.addLibrary', SCENE_BUNDLE_MODULE_BUILD+' const lib=b.addLibrary', 1)
    write(out,'build.zig',build)
    write(out,'build.zig.zon','.{ .name = .bugu_runtime_preview, .fingerprint = 0xdec356c7aeb725c2, .version = "0.0.0", .minimum_zig_version = "0.16.0", .paths = .{ "build.zig", "build.zig.zon", "src", "licenses" } }\n')
    if owned_scene_cycle or scene_project:
        zon=out/'build.zig.zon'
        zon.write_text(zon.read_text().replace('"src", "licenses"', '"src", "licenses", "examples"'))
    if owned_scene_cycle:
        scene_export=export_scene_cycle(out,read_source)
    if scene_project:
        project_export=export_scene_project(out,read_source)
    write(out,'examples/public_api_consumer.zig',read_source('tests/fixtures/sme/public_api_consumer.zig'))
    write(out,'examples/public_legacy_consumer.zig',read_source('tests/fixtures/sme/public_legacy_consumer.zig'))
    write(out,'examples/public_runtime_consumer.zig',read_source('tests/fixtures/sme/public_runtime_consumer.zig'))
    write(out,'examples/public_policy_envelope_consumer.zig',read_source('tests/fixtures/sme/public_policy_envelope_consumer.zig'))
    write(out,'examples/public_bound_session_consumer.zig',read_source('tests/fixtures/sme/public_bound_session_consumer.zig'))
    write(out,'examples/public_resident_rebind_consumer.zig',read_source('tests/fixtures/sme/public_resident_rebind_consumer.zig'))
    write(out,'examples/public_optional_owner_consumer.zig',read_source('tests/fixtures/sme/public_optional_owner_consumer.zig'))
    write(out,'examples/public_resident_stage_consumer.zig',read_source('tests/fixtures/sme/public_resident_stage_consumer.zig'))
    write(out,'examples/public_resident_graph_stage_consumer.zig',read_source('tests/fixtures/sme/public_resident_graph_stage_consumer.zig'))
    for filename in ['bank.hex','PROVENANCE.json','rebind-bank.hex','REBIND-PROVENANCE.json','optional-bank.hex','optional-contract.json','OPTIONAL-PROVENANCE.json','stage-plain-bank.hex','STAGE-PROVENANCE.json','graph-stage-plain-bank.hex','graph-stage-bank.hex','graph-stage-contract.json','GRAPH-STAGE-PROVENANCE.json']:
        write(out,'examples/public-runtime/'+filename,read_source('tests/fixtures/sme/public-runtime/'+filename))
    # Opt-in only: absent generated assets must not break the nine legacy profiles.
    # Generation and execution require a separately frozen, approved scope.
    if owned_stream_stage:
        write(out,'examples/public_owned_stream_stage_consumer.zig',read_source('tests/fixtures/sme/public_owned_stream_stage_consumer.zig'))
        for filename in ['owned-stream-stage-plain-bank.hex','owned-stream-stage-stream-bank.hex','owned-stream-stage-contract.json','OWNED-STREAM-STAGE-PROVENANCE.json']:
            write(out,'examples/public-runtime/'+filename,read_source('tests/fixtures/sme/public-runtime/'+filename))
    for p,text in [('bin/README.txt','Runtime-source preview; product compiler/GUI/debug binaries are not packaged.\n'),('schemas/README.txt','Source API declarations are authoritative; no standalone full-release schema package is claimed.\n'),('docs/README.md','# Runtime source preview\n\nOffline source package with pinned selected native dependencies. Build and import module `bugu_audio` using Zig 0.16.0. This is not TASK-023 full product packaging or release qualification. No physical audio is exercised by the compile-only consumer.\n')]:write(out,p,text)
    files=[]
    for p in sorted(out.rglob('*')):
        if p.is_file():
            data=p.read_bytes();files.append({'path':p.relative_to(out).as_posix(),'bytes':len(data),'sha256':hashlib.sha256(data).hexdigest()})
    manifest={'schema_version':1,'profile':'runtime-source-preview','source_commit':commit,'release_status':'not_qualified','module':'bugu_audio','dependency_pins':pins,'files':files,'excluded':'product binaries, private recordings, caches, credentials and physical-device qualification'}
    if owned_scene_cycle:manifest['owned_scene_cycle']=scene_export
    if scene_project:manifest['scene_project']=project_export
    write(out,'manifest.json',json.dumps(manifest,indent=2)+'\n');verify(out)
    return manifest

def consumer(package,zig,runtime=False,legacy=False,envelope=False,bound=False,rebind=False,optional=False,stage=False,graph_stage=False,owned_stream_stage=False):
    if sum((runtime,legacy,envelope,bound,rebind,optional,stage,graph_stage,owned_stream_stage))>1:raise ValueError("choose one consumer profile")
    # Execute only trusted locally generated packages. Hash integrity is not a
    # sandbox or authenticity proof for arbitrary third-party Zig build scripts.
    manifest=verify(package)
    before=hashlib.sha256((package/'manifest.json').read_bytes()).hexdigest()
    root = Path(tempfile.mkdtemp(prefix='bugu-public-consumer-', dir=package.parent))
    retain = False
    try:
        sample = 'public_owned_stream_stage_consumer.zig' if owned_stream_stage else 'public_resident_graph_stage_consumer.zig' if graph_stage else 'public_resident_stage_consumer.zig' if stage else 'public_optional_owner_consumer.zig' if optional else 'public_resident_rebind_consumer.zig' if rebind else 'public_bound_session_consumer.zig' if bound else 'public_policy_envelope_consumer.zig' if envelope else ('public_legacy_consumer.zig' if legacy else ('public_runtime_consumer.zig' if runtime else 'public_api_consumer.zig'))
        write(root,'main.zig',(package/'examples'/sample).read_bytes())
        if runtime or envelope or bound or rebind:
            write(root,'public-runtime/bank.hex',(package/'examples/public-runtime/bank.hex').read_bytes())
        if optional:
            for asset in ['optional-bank.hex','optional-contract.json']:
                write(root,'public-runtime/'+asset,(package/'examples/public-runtime'/asset).read_bytes())
        if rebind:
            write(root,'public-runtime/rebind-bank.hex',(package/'examples/public-runtime/rebind-bank.hex').read_bytes())
        if stage:
            for asset in ['stage-plain-bank.hex','optional-bank.hex','optional-contract.json','STAGE-PROVENANCE.json']:
                write(root,'public-runtime/'+asset,(package/'examples/public-runtime'/asset).read_bytes())
        if graph_stage:
            for asset in ['graph-stage-plain-bank.hex','graph-stage-bank.hex','graph-stage-contract.json','GRAPH-STAGE-PROVENANCE.json']:
                write(root,'public-runtime/'+asset,(package/'examples/public-runtime'/asset).read_bytes())
        if owned_stream_stage:
            for asset in ['owned-stream-stage-plain-bank.hex','owned-stream-stage-stream-bank.hex','owned-stream-stage-contract.json','OWNED-STREAM-STAGE-PROVENANCE.json']:
                write(root,'public-runtime/'+asset,(package/'examples/public-runtime'/asset).read_bytes())
        write(root,'build.zig.zon','.{ .name=.bugu_consumer_preview, .fingerprint=0x828e610c7bb95eac, .version="0.0.0", .dependencies=.{.bugu=.{.path='+json.dumps(__import__('os').path.relpath(package.resolve(),root).replace('\\','/'))+'}}, .paths=.{"build.zig","build.zig.zon","main.zig"} }')
        write(root,'build.zig','''const std=@import("std");
pub fn build(b:*std.Build) void {
 const target=b.standardTargetOptions(.{}); const optimize=b.standardOptimizeOption(.{});
 const package=b.dependency("bugu",.{.target=target,.optimize=optimize});
 const root=b.createModule(.{.root_source_file=b.path("main.zig"),.target=target,.optimize=optimize});
 root.addImport("bugu_audio",package.module("bugu_audio"));
 const exe=b.addExecutable(.{.name="public-api-consumer",.root_module=root,.use_llvm=true});
 b.installArtifact(exe);
 b.step("sme-package-consumer-build", "Compile the installed public consumer").dependOn(b.getInstallStep());
}''')
        env = bounded.child_environment(os.environ)
        retain = True  # Every post-launch exception retains the workspace/evidence.
        compiled = bounded.run_check([zig,'build','sme-package-consumer-build','-Doptimize=Debug','-j1','--summary','all'], root, env, 1800)
        if compiled['status'] != 'passed':
            retain = True  # Keep private diagnostics for every actual compile failure.
            raise RuntimeError('isolated consumer compilation failed: ' + json.dumps(compiled))
        executable=root/'zig-out'/'bin'/('public-api-consumer.exe' if os.name=='nt' else 'public-api-consumer')
        # Proposed new-profile budget only; execution approval is external to this selector.
        executed = bounded.run_check([str(executable)], root, env, 120 if owned_stream_stage else 30, expected_stdout=b'sme-public-owned-stream-stage-consumer: PASS\n' if owned_stream_stage else b'sme-public-resident-graph-stage-consumer: PASS\n' if graph_stage else b'sme-public-resident-stage-consumer: PASS\n' if stage else b'sme-public-optional-owner-consumer: PASS\n' if optional else b'R23_RESIDENT_REBIND_CONSUMER_OK\n' if rebind else b'R23_BOUND_SESSION_CONSUMER_OK\n' if bound else b'R23_POLICY_ENVELOPE_CONSUMER_OK\n' if envelope else (b'R23_LEGACY_CONSUMER_OK\n' if legacy else (b'R23_RUNTIME_CONSUMER_OK\n' if runtime else None)))
        if executed['status'] != 'passed':
            retain = True  # Failed execution is evidence, not an expendable cache.
            raise RuntimeError('isolated consumer execution failed: ' + json.dumps(executed))
        verify(package)
        if hashlib.sha256((package/'manifest.json').read_bytes()).hexdigest()!=before:
            raise ValueError('package changed during consumer execution')
        retain = owned_stream_stage  # New-profile ELF/workspace survives success for independent evidence capture.
    finally:
        if not retain: shutil.rmtree(root)
    verify(package)
    assert hashlib.sha256((package/'manifest.json').read_bytes()).hexdigest()==before
    result = {'schema_version':1,'profile':'runtime-source-preview','source_commit':manifest['source_commit'],'package_manifest_sha256':before,'isolated_public_consumer_compiled':True,'consumer_executed':True,'consumer_kind':'owned_stream_stage' if owned_stream_stage else 'resident_graph_stage_owner' if graph_stage else 'resident_stage_owner' if stage else 'resident_optional_owner' if optional else 'resident_stopped_rebind' if rebind else 'startup_owned_offline_session' if bound else 'inactive_policy_envelope' if envelope else ('legacy_wav_event' if legacy else ('runtime_sfx_music' if runtime else 'type_surface')),'compile_result':compiled,'execute_result':executed,'physical_audio':False,'full_product_release_qualified':False}
    if owned_stream_stage:result['evidence_workspace']=str(root)
    return result

def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--out',required=True);p.add_argument('--verify',action='store_true');p.add_argument('--compile-consumer',action='store_true');p.add_argument('--runtime-consumer',action='store_true');p.add_argument('--legacy-consumer',action='store_true');p.add_argument('--envelope-consumer',action='store_true');p.add_argument('--bound-session-consumer',action='store_true');p.add_argument('--resident-rebind-consumer',action='store_true');p.add_argument('--optional-owner-consumer',action='store_true');p.add_argument('--resident-stage-consumer',action='store_true');p.add_argument('--resident-graph-stage-consumer',action='store_true');p.add_argument('--owned-stream-stage-consumer',action='store_true',help='opt-in export or execution profile; requires generated assets and separately approved execution scope');p.add_argument('--owned-scene-cycle',action='store_true',help='opt-in source export only; standalone offline scene consumer, never executes');p.add_argument('--scene-project',action='store_true',help='opt-in public user-scene bundle consumer source; never executes');p.add_argument('--zig',default='zig');a=p.parse_args();root=Path(__file__).resolve().parents[2];out=Path(a.out)
    if not out.is_absolute():out=root/out
    if a.scene_project and a.owned_scene_cycle:
        raise ValueError('choose one scene source profile')
    if (a.owned_scene_cycle or a.scene_project) and a.compile_consumer:
        raise ValueError('scene-cycle is export-only; execute its scaffold under separately approved supervision')
    if a.compile_consumer:
        flags = {'owned_stream_stage':True} if a.owned_stream_stage_consumer else {}
        print(json.dumps(consumer(out,a.zig,a.runtime_consumer,a.legacy_consumer,a.envelope_consumer,a.bound_session_consumer,a.resident_rebind_consumer,a.optional_owner_consumer,a.resident_stage_consumer,a.resident_graph_stage_consumer,**flags)));return
    if a.verify:manifest=verify(out)
    else:
        if not out.resolve().is_relative_to(root/'zig-out'/'sme-package'):raise ValueError('export must be beneath zig-out/sme-package')
        flags={}
        if a.owned_stream_stage_consumer:flags['owned_stream_stage']=True
        if a.owned_scene_cycle:flags['owned_scene_cycle']=True
        if a.scene_project:flags['scene_project']=True
        manifest=export(root,out,**flags)
    print(json.dumps({'verified':True,'profile':manifest['profile'],'files':len(manifest['files']),'release_status':'not_qualified'}))
if __name__=='__main__':main()
