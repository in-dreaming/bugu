"""Synthetic bytes test verifier mechanics only; never native build qualification."""
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest import mock

spec=importlib.util.spec_from_file_location('product',Path(__file__).with_name('package_product.py'))
p=importlib.util.module_from_spec(spec);spec.loader.exec_module(p)

class ProductTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.addCleanup(self.tmp.cleanup)
        self.root=Path(self.tmp.name);self.base=self.root/'base';self.art=self.root/'art';self.base.mkdir();self.art.mkdir()
        self.commit='a'*40;self.tree='b'*40
        def base_file(path,data=b'unit fixture only\n'):
            dest=self.base/path;dest.parent.mkdir(parents=True,exist_ok=True);dest.write_bytes(data)
            return {'path':path,'bytes':len(data),'sha256':p.digest(dest)}
        paths=['build.zig','build.zig.zon','src/a.zig','bin/README.txt','schemas/README.txt','docs/README.md','examples/a.zig','licenses/bugu-LICENSE']
        self.bm={'schema_version':1,'profile':'runtime-source-preview','source_commit':self.commit,'dependency_pins':[],'files':[base_file(x) for x in paths]}
        (self.base/'manifest.json').write_text(json.dumps(self.bm))
        self.am={'schema_version':1,'profile':'product-artifact-input','source_commit':self.commit,'source_tree':self.tree,'runtime_manifest_sha256':p.digest(self.base/'manifest.json'),'target':'x86_64-linux-gnu','supported_targets':['x86_64-linux-gnu'],'versions':{k:'0.16.0' if k=='zig_minimum' else 'unit-only' for k in ['compiler','authoring','debugger','api','bank_schema','zig_minimum']},'gitlinks':[{'path':x,'commit':'c'*40} for x in sorted(p.PINS)],'files':[]}
        self.add('licenses/fixture-LICENSE','license',b'CC0 synthetic unit bytes')
        self.am['build_overlays']=[]
        for name,(commit,tree) in p.OVERLAYS.items():
            path='docs/build-evidence/'+name+'-source.json'
            proof={'schema_version':1,'kind':'verified_source_recovery','commit':commit,'tree':tree,'source_tree_verified':True,'source_delivery':'external_reviewed_archive','source_archive_kind':'git_bundle' if name=='gpu' else 'source_export','source_archive_sha256':'e'*64}
            self.add(path,'build_evidence',json.dumps(proof).encode());self.am['build_overlays'].append({'name':name,'commit':commit,'tree':tree,'evidence':path})
        for role in sorted(p.TOOLS):
            # Deliberately not ELF/PE: parser must not pretend magic proves origin.
            e=self.add('bin/sme-'+('debug' if role=='debugger' else role),'executable',b'NOT A NATIVE BINARY: unit fixture',role,True)
            proof={'schema_version':1,'tool':role,'source_commit':self.commit,'source_tree':self.tree,'target':self.am['target'],'artifact_sha256':e['sha256'],'tool_version':'unit-only','build_exit_code':0,'artifact_kind':'native_executable','build_overlays':[] if role=='compiler' else self.am['build_overlays'],'dependency_closure_complete':True,'bundled_dependencies':[],'system_requirements':['synthetic unit test only']}
            path='docs/build-evidence/'+role+'.json';self.add(path,'build_evidence',json.dumps(proof).encode());e['evidence']=path
        for role,kind,path in [('font','font','src/resources/sme/NotoSansCJKsc-Regular.otf'),('shader','shader','src/resources/sme/glyph_draw.slang'),('user_guide','documentation','docs/user-guide.md'),('api_reference','documentation','docs/api-reference.md'),('bank_schema','schema','schemas/bank.json')]:self.add(path,kind,b'synthetic unit resource',role)
        self.am['runtime_license_attribution']={e['path']:{'license_id':'LicenseRef-Unit-Only','license_file':'licenses/bugu-LICENSE'} for e in self.bm['files'] if e['path'] not in p.PLACEHOLDERS}
        self.save()
    def add(self,path,kind,data,role=None,executable=False):
        dest=self.art/path;dest.parent.mkdir(parents=True,exist_ok=True);dest.write_bytes(data);dest.chmod(0o755 if executable else 0o644)
        e={'path':path,'kind':kind,'bytes':len(data),'sha256':p.digest(dest),'license_id':'CC0-1.0','license_file':'licenses/fixture-LICENSE','executable':executable}
        if role:e['role']=role
        self.am['files'].append(e);return e
    def save(self):
        (self.art/'manifest.json').write_text(json.dumps(self.am));self.approved=p.digest(self.art/'manifest.json')
    def runtime_verify(self,root):
        m=json.loads((root/'manifest.json').read_text())
        for e in m['files']:
            self.assertEqual(e['sha256'],p.digest(root/e['path']))
        return m
    def preflight(self):return p.preflight(self.base,self.art,self.approved,self.runtime_verify)
    def test_missing_native_is_blocked_without_output(self):
        self.am['files']=[e for e in self.am['files'] if e.get('role')!='debugger'];(self.art/'bin/sme-debug').unlink();self.save()
        out=self.root/'out';r=p.assemble(self.base,self.art,out,self.approved,self.runtime_verify)
        self.assertEqual('blocked',r['status']);self.assertFalse(out.exists())
    def test_approved_manifest_required(self):
        self.assertEqual('blocked',p.preflight(self.base,self.art,None,self.runtime_verify)['status'])
        self.assertEqual('blocked',p.preflight(self.base,self.art,'d'*64,self.runtime_verify)['status'])
    def test_synthetic_assembly_and_exact_layout_not_release(self):
        out=self.root/'out';r=p.assemble(self.base,self.art,out,self.approved,self.runtime_verify)
        self.assertEqual('assembled_development_package',r['status']);m=p.verify(out)
        self.assertEqual(p.ROOTS,{x.name for x in out.iterdir()});self.assertEqual('not_qualified',m['release_status']);self.assertFalse(m['native_execution_qualified'])
        self.assertEqual('blocked',p.assemble(self.base,self.art,out,self.approved,self.runtime_verify)['status'])
    def test_extra_and_symlink_rejected(self):
        (self.art/'docs/extra').write_text('extra');self.assertEqual('blocked',self.preflight()['status']);(self.art/'docs/extra').unlink()
        try:(self.art/'docs/link').symlink_to(self.base/'build.zig')
        except OSError:self.skipTest('symlink unavailable')
        self.assertEqual('blocked',self.preflight()['status'])
    def test_paths_traversal_nfc_casefold_windows(self):
        for path in ['../secret','src/../secret','src//a','src/e\u0301','src/CON.txt','src/a.','src/a:b','src\\a']:
            with self.assertRaises(ValueError):p.safe_path(path)
        self.add('docs/USER-GUIDE.md','documentation',b'x');self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_wrong_identity_build_and_dependency_evidence(self):
        path=self.art/'docs/build-evidence/compiler.json'
        for field,value in [('source_commit','d'*40),('artifact_kind','static_library'),('build_exit_code',1),('build_exit_code',False),('dependency_closure_complete',False),('bundled_dependencies',['bin/missing.so'])]:
            old=path.read_bytes();proof=json.loads(old);proof[field]=value;path.write_text(json.dumps(proof))
            e=next(e for e in self.am['files'] if e['path']==path.relative_to(self.art).as_posix());e.update(bytes=path.stat().st_size,sha256=p.digest(path));self.save();self.assertEqual('blocked',self.preflight()['status'])
            path.write_bytes(old);e.update(bytes=len(old),sha256=p.digest(path));self.save()
    def test_license_resource_version_and_pin_required(self):
        for field in ['versions','gitlinks','supported_targets']:
            old=self.am.pop(field);self.save();self.assertEqual('blocked',self.preflight()['status']);self.am[field]=old
        self.am['files'][0]['license_file']='licenses/missing';self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_manifest_and_artifact_mutation_rejected(self):
        (self.art/'bin/sme-compiler').write_bytes(b'tampered');self.assertEqual('blocked',self.preflight()['status'])
    def test_postassembly_missing_extra_mode_and_provenance_rejected(self):
        out=self.root/'out';self.assertEqual('assembled_development_package',p.assemble(self.base,self.art,out,self.approved,self.runtime_verify)['status'])
        (out/'docs/extra').write_text('unlisted')
        with self.assertRaises(ValueError):p.verify(out)
        (out/'docs/extra').unlink();(out/p.ARTIFACT_PROOF).write_text('{}')
        with self.assertRaises(ValueError):p.verify(out)
    def test_correct_hash_wrong_resource_or_tool_path_rejected(self):
        for role in ['font','shader','compiler','authoring','debugger']:
            e=next(e for e in self.am['files'] if e.get('role')==role)
            old=e['path'];new=str(Path(old).with_name('wrong-'+Path(old).name))
            (self.art/old).rename(self.art/new);e['path']=new;self.save()
            self.assertEqual('blocked',self.preflight()['status'])
            (self.art/new).rename(self.art/old);e['path']=old;self.save()
    def test_missing_each_tool_or_resource_is_blocked(self):
        for role in sorted(p.TOOLS|{'font','shader'}):
            e=next(e for e in self.am['files'] if e.get('role')==role)
            e.pop('role');self.save();self.assertEqual('blocked',self.preflight()['status']);e['role']=role;self.save()
    def test_license_reference_cannot_point_to_other_kind(self):
        self.am['files'][0]['kind']='documentation';self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_executable_bit_checked_on_posix(self):
        if p.os.name!='posix':self.skipTest('POSIX execute mode contract')
        (self.art/'bin/sme-compiler').chmod(0o644);self.assertEqual('blocked',self.preflight()['status'])
    def test_runtime_licenses_must_be_explicit(self):
        self.am.pop('runtime_license_attribution');self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_zero_length_source_valid_but_required_resource_invalid(self):
        e=next(e for e in self.bm['files'] if e['path']=='src/a.zig');(self.base/e['path']).write_bytes(b'');e.update(bytes=0,sha256=p.digest(self.base/e['path']))
        (self.base/'manifest.json').write_text(json.dumps(self.bm));self.am['runtime_manifest_sha256']=p.digest(self.base/'manifest.json');self.save()
        out=self.root/'out';self.assertEqual('assembled_development_package',p.assemble(self.base,self.art,out,self.approved,self.runtime_verify)['status'])
        e=next(e for e in self.am['files'] if e.get('role')=='font');(self.art/e['path']).write_bytes(b'');e.update(bytes=0,sha256=p.digest(self.art/e['path']));self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_cc0_bank_cannot_be_blanket_relicensed(self):
        path='examples/public-runtime/bank.hex';dest=self.base/path;dest.parent.mkdir(parents=True);dest.write_text('00')
        self.bm['files'].append({'path':path,'bytes':2,'sha256':p.digest(dest)});(self.base/'manifest.json').write_text(json.dumps(self.bm));self.am['runtime_manifest_sha256']=p.digest(self.base/'manifest.json')
        self.am['runtime_license_attribution'][path]={'license_id':'MIT','license_file':'licenses/bugu-LICENSE'};self.save();self.assertEqual('blocked',self.preflight()['status'])
        self.am['runtime_license_attribution'][path]={'license_id':'CC0-1.0','license_file':'licenses/fixture-LICENSE'};self.save();self.assertEqual('ready_for_development_assembly',self.preflight()['status'])
    def test_overlay_is_required_and_wrong_pin_rejected(self):
        self.am['build_overlays'][0]['commit']='f'*40;self.save();self.assertEqual('blocked',self.preflight()['status'])
        self.am.pop('build_overlays');self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_runtime_vendor_pin_must_match_product(self):
        self.bm['dependency_pins']=[{'name':'ogg','commit':'d'*40,'licenses':['licenses/bugu-LICENSE']}]
        (self.base/'manifest.json').write_text(json.dumps(self.bm));self.am['runtime_manifest_sha256']=p.digest(self.base/'manifest.json');self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_vendor_cannot_point_to_root_license(self):
        path='src/vendor/ogg/a.c';dest=self.base/path;dest.parent.mkdir(parents=True);dest.write_text('x');e={'path':path,'bytes':1,'sha256':p.digest(dest)};self.bm['files'].append(e)
        lic='licenses/ogg/COPYING';dest=self.base/lic;dest.parent.mkdir(parents=True);dest.write_text('unit license');self.bm['files'].append({'path':lic,'bytes':12,'sha256':p.digest(dest)})
        self.bm['dependency_pins']=[{'name':'ogg','commit':'c'*40,'licenses':[lic]}]
        (self.base/'manifest.json').write_text(json.dumps(self.bm));self.am['runtime_manifest_sha256']=p.digest(self.base/'manifest.json')
        for x in (path,lic):self.am['runtime_license_attribution'][x]={'license_id':'LicenseRef-Unit','license_file':'licenses/bugu-LICENSE'}
        self.save();self.assertEqual('blocked',self.preflight()['status'])
    def test_file_license_id_must_match_its_license_record(self):
        e=next(e for e in self.am['files'] if e.get('role')=='font');e['license_id']='MIT';self.save()
        result=self.preflight();self.assertEqual('blocked',result['status']);self.assertIn('license ID/reference mismatch',result['reason'])
    def test_cc0_id_cannot_reference_differently_licensed_root(self):
        path='examples/public-runtime/bank.hex';dest=self.base/path;dest.parent.mkdir(parents=True);dest.write_text('00')
        self.bm['files'].append({'path':path,'bytes':2,'sha256':p.digest(dest)});(self.base/'manifest.json').write_text(json.dumps(self.bm));self.am['runtime_manifest_sha256']=p.digest(self.base/'manifest.json')
        self.am['runtime_license_attribution'][path]={'license_id':'CC0-1.0','license_file':'licenses/bugu-LICENSE'};self.save()
        result=self.preflight();self.assertEqual('blocked',result['status']);self.assertIn('runtime license ID/reference mismatch',result['reason'])
    def test_duplicate_json_key_rejected(self):
        (self.art/'manifest.json').write_text('{"schema_version":1,"schema_version":1}')
        self.approved=p.digest(self.art/'manifest.json');self.assertEqual('blocked',self.preflight()['status'])

if __name__=='__main__':unittest.main()
