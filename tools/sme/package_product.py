#!/usr/bin/env python3
"""Fail-closed product-development assembler. Never executes artifacts.

The approved artifact-manifest digest binds an independent engineering review;
it is NOT user permission or product qualification. It is an OUT-OF-BAND trust
input, not an
assertion discovered inside that manifest. A hash/magic/header alone is not
proof of build provenance or native execution. The accepting caller must have
reviewed the build evidence at that digest. This tool checks its consistency.
Runtime build files remain the runtime-source build, not a full tool rebuild.
"""
from pathlib import Path, PurePosixPath
import argparse
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import tempfile
import unicodedata

PROFILE = 'full-product-development'
ROOTS = {'build.zig', 'build.zig.zon', 'src', 'bin', 'schemas', 'examples', 'docs', 'licenses', 'manifest.json'}
TOOLS = {'compiler', 'authoring', 'debugger'}
PLACEHOLDERS = {'bin/README.txt','schemas/README.txt','docs/README.md'}
ARTIFACT_PROOF = 'docs/build-evidence/approved-artifact-input.json'
RUNTIME_PROOF = 'docs/build-evidence/runtime-source-input.json'
REQUIRED = TOOLS | {'font', 'shader', 'user_guide', 'api_reference', 'bank_schema'}
OVERLAYS = {'gpu':('a10efc991820a02aad3994a7b2a1a3d7c14bfe6c','e8a3ea42c3ff6c7364de2215d2de95cc76a5ddf0'), 'sdl':('d874d23965de94b45cb4d74fbdfbcee5e898439d','e2e2291286aff9422383aa4cc49e8994d9c774fd')}
PINS = {'third_party/' + n for n in ('freetype', 'in_dreaming_gpu', 'miniaudio', 'noto_cjk', 'ogg', 'opus', 'unicodetools')}
KINDS = {'source', 'executable', 'native_dependency', 'font', 'shader', 'documentation', 'schema', 'license', 'example', 'build_evidence'}
HEX64 = re.compile(r'[0-9a-f]{64}\Z')
HEX40 = re.compile(r'[0-9a-f]{40}\Z')


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(65536), b''): h.update(chunk)
    return h.hexdigest()


def load_json(path):
    def unique(pairs):
        result = {}
        for k, v in pairs:
            if k in result: raise ValueError('duplicate JSON key')
            result[k] = v
        return result
    if path.stat().st_size > 8 * 1024 * 1024: raise ValueError('manifest/evidence too large')
    return json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique)


def safe_path(value):
    if not isinstance(value, str) or not value or unicodedata.normalize('NFC', value) != value:
        raise ValueError('non-NFC or empty path')
    if '\\' in value or any(ord(c) < 32 for c in value) or ':' in value:
        raise ValueError('nonportable path')
    p = PurePosixPath(value)
    if p.is_absolute() or p.as_posix() != value or any(x in ('', '.', '..') for x in value.split('/')):
        raise ValueError('path escape or alias')
    for part in p.parts:
        if part.endswith((' ', '.')) or part.split('.')[0].upper() in {'CON','PRN','AUX','NUL',*(f'COM{i}' for i in range(1,10)),*(f'LPT{i}' for i in range(1,10))}:
            raise ValueError('nonportable path component')
    if p.parts[0] not in ROOTS or value == 'manifest.json': raise ValueError('unapproved root')
    return value


def checked_root(root):
    root = Path(root).absolute()
    if root.is_symlink() or not root.is_dir(): raise ValueError('root must be a real directory')
    # Reject linked ancestors too: no bytes outside the explicit input boundary.
    if any(p.is_symlink() for p in root.parents): raise ValueError('linked root ancestor')
    return root


def inventory(root):
    result = set(); aliases = {}
    for base, dirs, files in os.walk(root, followlinks=False):
        for name in dirs + files:
            p = Path(base) / name
            if p.is_symlink(): raise ValueError('symlink forbidden')
            rel = p.relative_to(root).as_posix()
            if rel != 'manifest.json': safe_path(rel)
            folded = rel.casefold()
            if folded in aliases and aliases[folded] != rel: raise ValueError('casefold collision')
            aliases[folded] = rel
            if p.is_file(): result.add(rel)
            elif not p.is_dir(): raise ValueError('special file forbidden')
    return result


def file_entry(root, entry):
    path = safe_path(entry['path']); p = root / path
    if not p.is_file() or p.is_symlink(): raise ValueError('missing regular file')
    if type(entry['bytes']) is not int or entry['bytes'] < 0 or p.stat().st_size != entry['bytes']:
        raise ValueError('invalid file size')
    if not HEX64.fullmatch(entry['sha256']) or digest(p) != entry['sha256']: raise ValueError('file digest mismatch')
    if entry['kind'] not in KINDS or type(entry['executable']) is not bool: raise ValueError('invalid file kind/mode')
    if os.name == 'posix' and bool(p.stat().st_mode & 0o111) != entry['executable']: raise ValueError('executable mode mismatch')
    if entry['kind'] == 'executable' and not entry['executable']: raise ValueError('executable lacks declared mode')
    for kind,prefix in [('executable','bin/'),('native_dependency','bin/'),('license','licenses/'),('build_evidence','docs/build-evidence/')]:
        if entry['kind']==kind and not path.startswith(prefix):raise ValueError('file kind outside its layout root')
    if not isinstance(entry.get('license_id'),str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.+-]{0,127}',entry['license_id']):raise ValueError('explicit SPDX or LicenseRef license_id required')
    if not entry['license_file'].startswith('licenses/'): raise ValueError('license reference missing')
    safe_path(entry['license_file'])
    return path


def check_files(root, entries, exact=True):
    actual = inventory(root); seen = set(); folded = set()
    for e in entries:
        p = file_entry(root, e)
        if p in seen or p.casefold() in folded: raise ValueError('duplicate file/path alias')
        seen.add(p); folded.add(p.casefold())
    if exact and actual != seen | {'manifest.json'}: raise ValueError('unlisted or missing file')
    for e in entries:
        if e['license_file'] not in seen or next(x for x in entries if x['path']==e['license_file'])['kind']!='license': raise ValueError('license file not in manifest or wrong kind')
        if next(x for x in entries if x['path']==e['license_file'])['license_id']!=e['license_id']:raise ValueError('license ID/reference mismatch')
    return seen


def validate_identity(m):
    if not HEX40.fullmatch(m['source_commit']) or not HEX40.fullmatch(m['source_tree']): raise ValueError('invalid source identity')
    if not HEX64.fullmatch(m['runtime_manifest_sha256']): raise ValueError('invalid runtime manifest identity')
    if not isinstance(m['target'], str) or not re.fullmatch(r'[a-z0-9_-]{3,80}', m['target']): raise ValueError('invalid target')
    if m.get('supported_targets') != [m['target']]: raise ValueError('only the explicitly packaged target may be declared supported')
    versions = m['versions']
    for key in ('compiler', 'authoring', 'debugger', 'api', 'bank_schema', 'zig_minimum'):
        if not isinstance(versions.get(key), str) or not versions[key].strip(): raise ValueError('missing tool/schema/API version')
    if versions['zig_minimum'] != '0.16.0': raise ValueError('unexpected minimum Zig version')
    pins = m['gitlinks']
    if len(pins) != len(PINS) or {p['path'] for p in pins} != PINS or any(not HEX40.fullmatch(p['commit']) for p in pins):
        raise ValueError('missing or invalid pinned gitlinks')


def check_product_payload(root, m):
    validate_identity(m)
    files = m['files']; names = check_files(root, files); by_path = {e['path']: e for e in files}
    roles = {}
    for e in files:
        if e.get('role') in REQUIRED:
            if e['role'] in roles: raise ValueError('duplicate required role')
            roles[e['role']] = e
    missing = REQUIRED - roles.keys()
    if missing: raise ValueError('missing required artifacts: ' + ','.join(sorted(missing)))
    for role, e in roles.items():
        kind, prefix = ('executable', 'bin/') if role in TOOLS else {
            'font': ('font','src/resources/sme/'), 'shader': ('shader','src/resources/sme/'),
            'bank_schema': ('schema','schemas/'), 'user_guide': ('documentation','docs/'),
            'api_reference': ('documentation','docs/')}[role]
        if e['bytes'] == 0 or e['kind'] != kind or not e['path'].startswith(prefix) or Path(e['path']).name.lower().startswith('readme'):
            raise ValueError('required artifact is wrong kind, location, or placeholder')
    fixed_resources={'font':'src/resources/sme/NotoSansCJKsc-Regular.otf','shader':'src/resources/sme/glyph_draw.slang'}
    for role,path in fixed_resources.items():
        if roles[role]['path']!=path:raise ValueError('resource path differs from production resolver')
    suffix='.exe' if 'windows' in m['target'].split('-') else ''
    overlays=m['build_overlays']
    if len(overlays)!=2 or {x['name'] for x in overlays}!=set(OVERLAYS):raise ValueError('explicit GPU/SDL build overlays required')
    for overlay in overlays:
        if (overlay['commit'],overlay['tree'])!=OVERLAYS[overlay['name']]:raise ValueError('wrong qualified overlay identity')
        path=safe_path(overlay['evidence'])
        if path not in names or by_path[path]['kind']!='build_evidence':raise ValueError('overlay reproduction evidence missing')
        proof=load_json(root/path)
        if proof.get('schema_version')!=1 or proof.get('kind')!='verified_source_recovery' or proof.get('commit')!=overlay['commit'] or proof.get('tree')!=overlay['tree'] or proof.get('source_tree_verified') is not True or proof.get('source_delivery')!='external_reviewed_archive' or proof.get('source_archive_kind') not in {'git_bundle','source_export'} or not HEX64.fullmatch(proof.get('source_archive_sha256','')):
            raise ValueError('invalid overlay source recovery evidence')
    for tool in TOOLS:
        expected='bin/sme-'+('debug' if tool=='debugger' else tool)+suffix
        if roles[tool]['path']!=expected:raise ValueError('tool installation filename differs from production')
        e = roles[tool]; evidence_path = safe_path(e['evidence'])
        if evidence_path not in names or by_path[evidence_path]['kind'] != 'build_evidence': raise ValueError('build evidence missing')
        proof = load_json(root / evidence_path)
        # This is checked evidence, NOT a magic-byte executable detector.
        if proof.get('schema_version') != 1 or proof.get('tool') != tool or proof.get('source_commit') != m['source_commit'] or proof.get('source_tree') != m['source_tree'] or proof.get('target') != m['target']:
            raise ValueError('build evidence source/target mismatch')
        if proof.get('artifact_sha256') != e['sha256'] or proof.get('tool_version') != m['versions'][tool] or (type(proof.get('build_exit_code')) is not int or proof['build_exit_code'] != 0) or proof.get('artifact_kind') != 'native_executable':
            raise ValueError('unverified executable build')
        if proof.get('build_overlays') != ([] if tool=='compiler' else overlays):raise ValueError('tool overlay evidence differs from declared build inputs')
        if proof.get('dependency_closure_complete') is not True: raise ValueError('native dependency closure unverified')
        # Record system ABI requirements separately; never call them bundled.
        if not isinstance(proof.get('system_requirements'), list) or not all(isinstance(x,str) and x for x in proof['system_requirements']): raise ValueError('system ABI declaration missing')
        dependencies = proof.get('bundled_dependencies')
        if not isinstance(dependencies, list) or len(set(dependencies)) != len(dependencies): raise ValueError('invalid closure list')
        for dep in dependencies:
            if dep not in names or by_path[dep]['kind'] != 'native_dependency': raise ValueError('bundled dependency missing')
    return roles


def runtime_licenses(bm, am):
    # No guessed blanket MIT attribution: the approved input explicitly maps
    # every copied source/vendor/example byte to its own license evidence.
    copied={e['path'] for e in bm['files']} - PLACEHOLDERS
    attribution=am['runtime_license_attribution']
    if not isinstance(attribution,dict) or set(attribution)!=copied:raise ValueError('incomplete runtime license attribution')
    pins={x['path']:x['commit'] for x in am['gitlinks']}
    for dep in bm['dependency_pins']:
        if pins.get('third_party/'+dep['name'])!=dep['commit']:raise ValueError('runtime vendor pin differs from product pin')
    licenses={e['path'] for e in bm['files'] if e['path'].startswith('licenses/')} | {e['path'] for e in am['files'] if e['kind']=='license'}
    for path, claim in attribution.items():
        if set(claim)!={'license_id','license_file'} or not isinstance(claim['license_id'],str) or not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9.+-]{0,127}',claim['license_id']):raise ValueError('invalid runtime license claim')
        if claim['license_file'] not in licenses:raise ValueError('runtime license evidence missing')
        target_id=(attribution[claim['license_file']]['license_id'] if claim['license_file'] in attribution else next(x['license_id'] for x in am['files'] if x['path']==claim['license_file']))
        if target_id!=claim['license_id']:raise ValueError('runtime license ID/reference mismatch')
        safe_path(claim['license_file'])
        for dep in bm['dependency_pins']:
            if path.startswith('src/vendor/'+dep['name']+'/') and claim['license_file'] not in dep['licenses']:raise ValueError('vendor license does not reference its preserved pinned license')
        if path in {'examples/public-runtime/bank.hex','examples/public-runtime/PROVENANCE.json'} and claim['license_id']!='CC0-1.0':raise ValueError('synthetic QA bank must preserve its explicit CC0 declaration')
    return attribution

def runtime_module():
    spec = importlib.util.spec_from_file_location('product_runtime_base', Path(__file__).with_name('package_runtime.py'))
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module


def preflight(base, artifacts, approved_digest, runtime_verify=None):
    try:
        base, artifacts = checked_root(base), checked_root(artifacts)
        if not isinstance(approved_digest, str) or not HEX64.fullmatch(approved_digest): raise ValueError('external approved artifact manifest digest required')
        if digest(artifacts/'manifest.json') != approved_digest: raise ValueError('artifact manifest not approved')
        inventory(base)
        bm = (runtime_verify or runtime_module().verify)(base)
        if bm.get('profile') != 'runtime-source-preview': raise ValueError('wrong base profile')
        am = load_json(artifacts/'manifest.json')
        if am.get('schema_version') != 1 or am.get('profile') != 'product-artifact-input': raise ValueError('wrong artifact profile')
        check_product_payload(artifacts, am)
        runtime_licenses(bm, am)
        if bm['source_commit'] != am['source_commit'] or digest(base/'manifest.json') != am['runtime_manifest_sha256']:
            raise ValueError('runtime/artifact source identity mismatch')
        return {'status':'ready_for_development_assembly','release_status':'not_qualified','artifact_manifest_sha256':approved_digest}
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        return {'status':'blocked','release_status':'not_qualified','reason':str(e)}


def verify(root):
    root = checked_root(root); m = load_json(root/'manifest.json')
    if m.get('schema_version') != 1 or m.get('profile') != PROFILE or m.get('release_status') != 'not_qualified': raise ValueError('wrong product profile/verdict')
    if {p.name for p in root.iterdir()} != ROOTS: raise ValueError('wrong product root layout')
    if m.get('runtime_build_scope') != 'runtime_library_only' or m.get('native_execution_qualified') is not False: raise ValueError('unsupported qualification claim')
    if m.get('native_source_rebuild_scope')!='external_reviewed_overlays_required':raise ValueError('native clean-clone rebuild is not established')
    if m.get('required_release_gates') != 'external_TASK001_TASK027_ledger_not_satisfied_by_assembly': raise ValueError('release gates missing')
    if not HEX64.fullmatch(m.get('approved_artifact_manifest_sha256','')): raise ValueError('approval provenance missing')
    check_product_payload(root, m)
    if digest(root/ARTIFACT_PROOF) != m['approved_artifact_manifest_sha256'] or digest(root/RUNTIME_PROOF) != m['runtime_manifest_sha256']:
        raise ValueError('preserved input manifest digest mismatch')
    am=load_json(root/ARTIFACT_PROOF);bm=load_json(root/RUNTIME_PROOF)
    if am.get('profile')!='product-artifact-input' or bm.get('profile')!='runtime-source-preview': raise ValueError('input profile mismatch')
    for key in ('source_commit','source_tree','target','versions','gitlinks','supported_targets','runtime_manifest_sha256','runtime_license_attribution','build_overlays'):
        if am[key]!=m[key]:raise ValueError('approved provenance differs from package')
    if bm['source_commit']!=m['source_commit']:raise ValueError('base source mismatch')
    attribution=runtime_licenses(bm,am)
    combined={e['path']:e for e in m['files']}
    expected={ARTIFACT_PROOF,RUNTIME_PROOF}
    for e in am['files']:
        if combined.get(e['path'])!=e:raise ValueError('approved artifact declaration changed')
        expected.add(e['path'])
    for e in bm['files']:
        if e['path'] in PLACEHOLDERS:continue
        expected.add(e['path'])
        if any(combined[e['path']][k]!=attribution[e['path']][k] for k in ('license_id','license_file')):raise ValueError('runtime license attribution changed')
        if any(combined[e['path']][k]!=e[k] for k in ('bytes','sha256')):raise ValueError('runtime base bytes changed')
    if expected!=combined.keys():raise ValueError('undeclared merged entry')
    return m


def assemble(base, artifacts, out, approved_digest, runtime_verify=None):
    check = preflight(base, artifacts, approved_digest, runtime_verify)
    if check['status'] == 'blocked': return check
    base, artifacts, out = Path(base).absolute(), Path(artifacts).absolute(), Path(out).absolute()
    if out.exists() or out.is_symlink(): return {'status':'blocked','release_status':'not_qualified','reason':'output already exists'}
    # A local trusted staging parent is required; never nest output in either input.
    if not out.parent.is_dir() or any(p.is_symlink() for p in [out.parent,*out.parents]) or any(out.is_relative_to(p) for p in (base,artifacts)):
        return {'status':'blocked','release_status':'not_qualified','reason':'unsafe output boundary'}
    stage = Path(tempfile.mkdtemp(prefix='.product-stage-', dir=out.parent))
    try:
        bm = load_json(base/'manifest.json'); am = load_json(artifacts/'manifest.json')
        # Runtime preview placeholders are explicitly replaced, not product evidence.
        placeholders = PLACEHOLDERS
        entries = {}
        for e in bm['files']:
            if e['path'] in placeholders: continue
            p = safe_path(e['path']); src = base/p; dest = stage/p; dest.parent.mkdir(parents=True,exist_ok=True); shutil.copyfile(src,dest)
            executable = bool(src.stat().st_mode & 0o111); dest.chmod(0o755 if executable else 0o644)
            claim=am['runtime_license_attribution'][p]
            kind = 'license' if p.startswith('licenses/') else ('example' if p.startswith('examples/') else 'source')
            entries[p] = {**e, 'kind':kind, **claim, 'executable':executable}
        for e in am['files']:
            p = e['path']
            if p in entries: raise ValueError('artifact overwrites runtime source')
            dest=stage/p;dest.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(artifacts/p,dest);dest.chmod(0o755 if e['executable'] else 0o644);entries[p]=e
        for path, source in [(ARTIFACT_PROOF,artifacts/'manifest.json'),(RUNTIME_PROOF,base/'manifest.json')]:
            if path in entries: raise ValueError('reserved provenance path collision')
            dest=stage/path;dest.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(source,dest);dest.chmod(0o644)
            entries[path]={'path':path,'bytes':dest.stat().st_size,'sha256':digest(dest),'kind':'build_evidence',**am['runtime_license_attribution']['licenses/bugu-LICENSE'],'executable':False}
        m={**am,'profile':PROFILE,'files':list(entries.values()),'approved_artifact_manifest_sha256':approved_digest,'release_status':'not_qualified','runtime_build_scope':'runtime_library_only','native_execution_qualified':False,'native_source_rebuild_scope':'external_reviewed_overlays_required','required_release_gates':'external_TASK001_TASK027_ledger_not_satisfied_by_assembly'}
        (stage/'manifest.json').write_text(json.dumps(m,indent=2)+'\n');verify(stage)
        # Input digests must still match after copying; staged per-file checks also
        # authenticate every copied byte against the original declarations.
        again=preflight(base,artifacts,approved_digest,runtime_verify)
        if again['status']=='blocked': raise ValueError('inputs changed during assembly')
        if out.exists(): raise ValueError('output appeared during assembly')
        stage.rename(out)
        return {'status':'assembled_development_package','release_status':'not_qualified','manifest_sha256':digest(out/'manifest.json'),'files':len(entries),'native_execution_qualified':False}
    except (OSError,ValueError,KeyError,TypeError,AttributeError) as e:
        return {'status':'blocked','release_status':'not_qualified','reason':str(e)}
    finally:
        if stage.exists(): shutil.rmtree(stage)


def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--base');p.add_argument('--artifacts');p.add_argument('--approved-artifact-manifest-sha256');p.add_argument('--out');p.add_argument('--verify');a=p.parse_args()
    if a.verify:
        try: verify(Path(a.verify)); result={'status':'integrity_verified','release_status':'not_qualified','native_execution_qualified':False}
        except (OSError,ValueError,KeyError,TypeError,AttributeError) as e: result={'status':'blocked','release_status':'not_qualified','reason':str(e)}
    else:
        if not a.base or not a.artifacts:p.error('--base and --artifacts required')
        result=assemble(a.base,a.artifacts,a.out,a.approved_artifact_manifest_sha256) if a.out else preflight(a.base,a.artifacts,a.approved_artifact_manifest_sha256)
    print(json.dumps(result));return int(result['status']=='blocked')

if __name__=='__main__':raise SystemExit(main())
