import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest import mock
import hashlib,json
spec=importlib.util.spec_from_file_location('package_runtime',Path(__file__).with_name('package_runtime.py'))
p=importlib.util.module_from_spec(spec);spec.loader.exec_module(p)
class PackageTests(unittest.TestCase):
 def test_balanced_entries_preserve_strings(self):
  self.assertEqual(['.{ .name="a", .url="https://host/{}", .imports=.{.{ .name="b" }} }'],p.entries('.{ // comment\n.modules=.{.{ .name="a", .url="https://host/{}", .imports=.{.{ .name="b" }} }} }','modules'))
 def make(self,root):
  for name in p.ROOTS-{'manifest.json'}:
   if '.' in name:p.write(root,name,'fixture')
   else:p.write(root,name+'/README','fixture')
  files=[{'path':f.relative_to(root).as_posix(),'bytes':len(f.read_bytes()),'sha256':hashlib.sha256(f.read_bytes()).hexdigest()} for f in root.rglob('*') if f.is_file()]
  p.write(root,'manifest.json',json.dumps({'schema_version':1,'profile':'runtime-source-preview','files':files}))
 def test_source_snapshot_uses_only_regular_commit_blobs(self):
  tree=b'100644 blob aaaaa\tbuild_support/sme_tasks/task-001.zon\0' + b'120000 blob bbbbb\tsrc/escape.zig\0'
  with mock.patch.object(p,'git',side_effect=[tree,b'committed bytes']) as git:
   tracked,read=p.source_snapshot(Path('/unused'),'f'*40)
   self.assertEqual(['build_support/sme_tasks/task-001.zon','src/escape.zig'],tracked)
   self.assertEqual(b'committed bytes',read(tracked[0]))
   with self.assertRaises(ValueError):read('src/escape.zig')
   with self.assertRaises(KeyError):read('build_support/sme_tasks/untracked.zon')
   self.assertEqual(('cat-file','blob','aaaaa'),git.call_args.args[1:])
 def test_consumer_unknown_custody_retains_workspace_and_filters_environment(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_api_consumer.zig','pub fn main() void {}')
   failed={'status':'failed','custody_unknown':True}
   with mock.patch.object(p,'verify',return_value={}), mock.patch.object(p.bounded,'run_check',return_value=failed) as run, mock.patch.dict(p.os.environ,{'SECRET':'private','SME_LIVE_SEMANTIC_MODE':'record'}):
    with self.assertRaises(RuntimeError):p.consumer(package,'zig')
   self.assertEqual(1,run.call_count)
   self.assertNotIn('SECRET',run.call_args.args[2]);self.assertNotIn('SME_LIVE_SEMANTIC_MODE',run.call_args.args[2])
   self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_spawn_exception_retains_workspace(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_api_consumer.zig','pub fn main() void {}')
   with mock.patch.object(p,'verify',return_value={}), mock.patch.object(p.bounded,'run_check',side_effect=OSError('spawn unavailable')):
    with self.assertRaises(OSError):p.consumer(package,'zig')
   self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_runtime_consumer_copies_asset_requires_exact_success_and_only_cleans_success(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_runtime_consumer.zig','pub fn main() void {}')
   p.write(package,'examples/public-runtime/bank.hex','0102')
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual('0102',(cwd/'public-runtime/bank.hex').read_text())
    if len(argv)==1:self.assertEqual(b'R23_RUNTIME_CONSUMER_OK\n',kwargs['expected_stdout'])
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}), mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',True)
   self.assertEqual(2,check.call_count);self.assertEqual('runtime_sfx_music',result['consumer_kind'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_envelope_consumer_copies_asset_requires_distinct_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_policy_envelope_consumer.zig','pub fn main() void {}')
   p.write(package,'examples/public-runtime/bank.hex','0102')
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual('0102',(cwd/'public-runtime/bank.hex').read_text())
    if len(argv)==1:self.assertEqual(b'R23_POLICY_ENVELOPE_CONSUMER_OK\n',kwargs['expected_stdout'])
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}), mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',envelope=True)
   self.assertEqual(2,check.call_count);self.assertEqual('inactive_policy_envelope',result['consumer_kind'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_bound_consumer_copies_asset_requires_distinct_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_bound_session_consumer.zig','pub fn main() void {}')
   p.write(package,'examples/public-runtime/bank.hex','0102')
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual('0102',(cwd/'public-runtime/bank.hex').read_text())
    if len(argv)==1:self.assertEqual(b'R23_BOUND_SESSION_CONSUMER_OK\n',kwargs['expected_stdout'])
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}), mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',bound=True)
   self.assertEqual(2,check.call_count);self.assertEqual('startup_owned_offline_session',result['consumer_kind'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_rebind_consumer_copies_both_banks_requires_distinct_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_resident_rebind_consumer.zig','pub fn main() void {}')
   p.write(package,'examples/public-runtime/bank.hex','0102');p.write(package,'examples/public-runtime/rebind-bank.hex','0304')
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual('0102',(cwd/'public-runtime/bank.hex').read_text());self.assertEqual('0304',(cwd/'public-runtime/rebind-bank.hex').read_text())
    if len(argv)==1:self.assertEqual(b'R23_RESIDENT_REBIND_CONSUMER_OK\n',kwargs['expected_stdout'])
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}), mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',rebind=True)
   self.assertEqual(2,check.call_count);self.assertEqual('resident_stopped_rebind',result['consumer_kind'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_rebind_consumer_rejects_other_profile_flags(self):
  for flags in [(True,False,False,False),(False,True,False,False),(False,False,True,False),(False,False,False,True),(True,True,True,True)]:
   with mock.patch.object(p,'verify') as verify, mock.patch.object(p.bounded,'run_check') as run:
    with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',*flags,rebind=True)
    verify.assert_not_called();run.assert_not_called()
 def test_optional_consumer_copies_only_own_assets_and_requires_distinct_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_optional_owner_consumer.zig','pub fn main() void {}')
   p.write(package,'examples/public-runtime/optional-bank.hex','0102');p.write(package,'examples/public-runtime/optional-contract.json','{"schema":1}')
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual('0102',(cwd/'public-runtime/optional-bank.hex').read_text())
    self.assertEqual('{"schema":1}',(cwd/'public-runtime/optional-contract.json').read_text())
    self.assertFalse((cwd/'public-runtime/bank.hex').exists())
    if len(argv)==1:self.assertEqual(b'sme-public-optional-owner-consumer: PASS\n',kwargs['expected_stdout'])
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}), mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',optional=True)
   self.assertEqual(2,check.call_count);self.assertEqual('resident_optional_owner',result['consumer_kind'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_optional_consumer_rejects_other_profile_flags_before_verify_or_spawn(self):
  for flag in ['runtime','legacy','envelope','bound','rebind']:
   with mock.patch.object(p,'verify') as verify, mock.patch.object(p.bounded,'run_check') as run:
    with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',optional=True,**{flag:True})
    verify.assert_not_called();run.assert_not_called()
 def test_consumer_profiles_are_exclusive(self):
  for runtime,legacy,envelope in [(True,True,False),(True,False,True),(False,True,True),(True,True,True)]:
   with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',runtime,legacy,envelope)
 def test_bound_consumer_rejects_other_profile_flags(self):
  for runtime,legacy,envelope in [(True,False,False),(False,True,False),(False,False,True),(True,True,True)]:
   with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',runtime,legacy,envelope,True)
 def test_legacy_consumer_requires_exact_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package=Path(d)/'package';package.mkdir()
   p.write(package,'manifest.json','{}');p.write(package,'examples/public_legacy_consumer.zig','pub fn main() void {}')
   with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}), mock.patch.object(p.bounded,'run_check',return_value={'status':'passed','custody_unknown':False}) as run:
    result=p.consumer(package,'zig',legacy=True)
   self.assertEqual(b'R23_LEGACY_CONSUMER_OK\n',run.call_args.kwargs['expected_stdout'])
   self.assertEqual('legacy_wav_event',result['consumer_kind'])
 def test_missing_extra_changed_fail(self):
  with tempfile.TemporaryDirectory() as d:
   root=Path(d);self.make(root);p.verify(root)
   p.write(root,'src/manifest.json','extra')
   with self.assertRaises(ValueError):p.verify(root)
   (root/'src/manifest.json').unlink();p.write(root,'src/README','changed')
   with self.assertRaises(ValueError):p.verify(root)
   (root/'src/README').unlink()
   with self.assertRaises(ValueError):p.verify(root)
 def test_manifest_path_escape_fails(self):
  with tempfile.TemporaryDirectory() as d:
   root=Path(d);self.make(root);m=json.loads((root/'manifest.json').read_text());m['files'][0]['path']='../private';p.write(root,'manifest.json',json.dumps(m))
   with self.assertRaises(ValueError):p.verify(root)
 def make_stage_package(self,directory):
  # Synthetic files for selector/custody tests, never runtime evidence.
  package=Path(directory)/'package';package.mkdir()
  p.write(package,'manifest.json','{}')
  p.write(package,'examples/public_resident_stage_consumer.zig','pub fn main() void {}')
  assets={'stage-plain-bank.hex':'0102','optional-bank.hex':'0304','optional-contract.json':'{"schema":1}','STAGE-PROVENANCE.json':'{"source_commit_claim":"synthetic"}'}
  for asset,data in assets.items():p.write(package,'examples/public-runtime/'+asset,data)
  return package,assets
 def test_stage_consumer_copies_four_own_assets_and_requires_exact_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package,assets=self.make_stage_package(d)
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual(set(assets),{path.name for path in (cwd/'public-runtime').iterdir()})
    for asset,data in assets.items():self.assertEqual(data,(cwd/'public-runtime'/asset).read_text())
    self.assertFalse((cwd/'public-runtime/bank.hex').exists());self.assertFalse((cwd/'public-runtime/rebind-bank.hex').exists())
    if len(argv)==1:
     self.assertEqual(30,timeout);self.assertEqual(b'sme-public-resident-stage-consumer: PASS\n',kwargs['expected_stdout'])
    else:
     self.assertEqual(['zig','build','sme-package-consumer-build','-Doptimize=Debug','-j1','--summary','all'],argv)
     self.assertEqual(1800,timeout)
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}),mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',stage=True)
   self.assertEqual(2,check.call_count);self.assertEqual('resident_stage_owner',result['consumer_kind'])
   self.assertFalse(result['physical_audio']);self.assertFalse(result['full_product_release_qualified'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_stage_consumer_rejects_every_other_profile_before_verify_or_spawn(self):
  for flag in ['runtime','legacy','envelope','bound','rebind','optional']:
   with self.subTest(flag=flag),mock.patch.object(p,'verify') as verify,mock.patch.object(p.bounded,'run_check') as run:
    with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',stage=True,**{flag:True})
    verify.assert_not_called();run.assert_not_called()
 def test_stage_compile_failure_retains_workspace_and_never_executes(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,assets=self.make_stage_package(d)
    failed={'status':'failed','custody_unknown':unknown}
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',return_value=failed) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',stage=True)
    self.assertEqual(1,run.call_count)
    retained=list(Path(d).glob('bugu-public-consumer-*'));self.assertEqual(1,len(retained))
    for asset,data in assets.items():self.assertEqual(data,(retained[0]/'public-runtime'/asset).read_text())
 def test_stage_execute_failure_or_unknown_custody_retains_workspace(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,_=self.make_stage_package(d)
    outcomes=[{'status':'passed','custody_unknown':False},{'status':'failed','custody_unknown':unknown,'expected_output_match':False}]
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',stage=True)
    self.assertEqual(2,run.call_count)
    self.assertEqual(b'sme-public-resident-stage-consumer: PASS\n',run.call_args.kwargs['expected_stdout'])
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_stage_post_launch_exception_retains_workspace(self):
  for phase in ['compile','execute']:
   with self.subTest(phase=phase),tempfile.TemporaryDirectory() as d:
    package,_=self.make_stage_package(d)
    outcomes=[OSError('synthetic spawn exception')] if phase=='compile' else [{'status':'passed','custody_unknown':False},OSError('synthetic execute exception')]
    with mock.patch.object(p,'verify',return_value={'source_commit':'c'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(OSError):p.consumer(package,'zig',stage=True)
    self.assertEqual(1 if phase=='compile' else 2,run.call_count)
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_stage_missing_asset_fails_before_launch_and_cleans_unused_workspace(self):
  with tempfile.TemporaryDirectory() as d:
   package,_=self.make_stage_package(d)
   (package/'examples/public-runtime/STAGE-PROVENANCE.json').unlink()
   with mock.patch.object(p,'verify',return_value={'source_commit':'d'*40}),mock.patch.object(p.bounded,'run_check') as run:
    with self.assertRaises(FileNotFoundError):p.consumer(package,'zig',stage=True)
   run.assert_not_called();self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_stage_cli_forwards_only_new_tail_selector(self):
  argv=['package_runtime.py','--out','/not-run/package','--compile-consumer','--resident-stage-consumer','--zig','fake-zig']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'consumer',return_value={'synthetic':True}) as consumer,mock.patch('builtins.print'):
   p.main()
  consumer.assert_called_once_with(Path('/not-run/package'),'fake-zig',False,False,False,False,False,False,True,False)
 def test_export_preserves_prior_samples_and_adds_stage_bytes_from_snapshot(self):
  # Mock source/dependency reads only. This does not compile or execute a package.
  samples=['public_api_consumer.zig','public_legacy_consumer.zig','public_runtime_consumer.zig','public_policy_envelope_consumer.zig','public_bound_session_consumer.zig','public_resident_rebind_consumer.zig','public_optional_owner_consumer.zig','public_resident_stage_consumer.zig','public_resident_graph_stage_consumer.zig']
  assets=['bank.hex','PROVENANCE.json','rebind-bank.hex','REBIND-PROVENANCE.json','optional-bank.hex','optional-contract.json','OPTIONAL-PROVENANCE.json','stage-plain-bank.hex','STAGE-PROVENANCE.json','graph-stage-plain-bank.hex','graph-stage-bank.hex','graph-stage-contract.json','GRAPH-STAGE-PROVENANCE.json']
  source={'src/bugu_audio.zig':b'// synthetic runtime source\n','tools/sme_compiler/stream_index.zig':b'// synthetic index\n','build_support/sme_steps.zig':b'// synthetic steps\n','LICENSE':b'synthetic root license\n','build.zig':b'fn addMiniaudio(module: anytype, target: anytype) void {}\nfn next() void {}\n'}
  for sample in samples:source['tests/fixtures/sme/'+sample]=('synthetic sample:'+sample).encode()
  for asset in assets:source['tests/fixtures/sme/public-runtime/'+asset]=('synthetic asset:'+asset).encode()
  with tempfile.TemporaryDirectory() as d:
   root=Path(d)/'source';out=Path(d)/'package';commit='a'*40;pin='d'*40
   def fake_git(path,*args):
    if path==root:
     if args==('status','--porcelain','--untracked-files=no'):return b''
     if args==('rev-parse','HEAD'):return (commit+'\n').encode()
     if len(args)==3 and args[:2]==('ls-tree',commit) and args[2].startswith('third_party/'):
      return ('160000 commit '+pin+'\t'+args[2]+'\n').encode()
    elif path.parent==root/'third_party' and path.name in ['miniaudio','ogg','opus']:
     if args==('rev-parse','HEAD'):return (pin+'\n').encode()
     if args==('ls-tree','-r',pin):return b'100644 blob licenseblob\tLICENSE\n100644 blob sourceblob\tstub.c\n'
     if args==('cat-file','blob','licenseblob'):return b'synthetic dependency license\n'
     if args==('cat-file','blob','sourceblob'):return b'/* synthetic C source */\n'
    raise AssertionError((path,args))
   with mock.patch.object(p,'git',side_effect=fake_git),mock.patch.object(p,'source_snapshot',return_value=(sorted(source),source.__getitem__)):
    manifest=p.export(root,out)
   for sample in samples:self.assertEqual(source['tests/fixtures/sme/'+sample],(out/'examples'/sample).read_bytes())
   for asset in assets:self.assertEqual(source['tests/fixtures/sme/public-runtime/'+asset],(out/'examples/public-runtime'/asset).read_bytes())
   self.assertEqual(commit,manifest['source_commit']);self.assertEqual('not_qualified',manifest['release_status'])
   self.assertEqual(manifest,p.verify(out))
   self.assertNotIn('owned_scene_cycle',manifest)
   self.assertFalse((out/'src/scene_script_host.zig').exists())
   self.assertFalse((out/'examples/scene-cycle').exists())
   self.assertNotIn('bugu_scene_script',(out/'build.zig').read_text())
 def make_graph_stage_package(self,directory):
  # Synthetic selector assets only; not graph generation or runtime evidence.
  package=Path(directory)/'package';package.mkdir()
  p.write(package,'manifest.json','{}')
  p.write(package,'examples/public_resident_graph_stage_consumer.zig','// graph selector source\npub fn main() void {}')
  assets={'graph-stage-plain-bank.hex':'0102','graph-stage-bank.hex':'0304','graph-stage-contract.json':'{"schema":1}','GRAPH-STAGE-PROVENANCE.json':'{"source_commit_claim":"synthetic"}'}
  for asset,data in assets.items():p.write(package,'examples/public-runtime/'+asset,data)
  return package,assets
 def test_graph_stage_consumer_copies_only_four_own_assets_and_requires_exact_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package,assets=self.make_graph_stage_package(d)
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual((package/'examples/public_resident_graph_stage_consumer.zig').read_bytes(),(cwd/'main.zig').read_bytes())
    self.assertEqual(set(assets),{path.name for path in (cwd/'public-runtime').iterdir()})
    for asset,data in assets.items():self.assertEqual(data,(cwd/'public-runtime'/asset).read_text())
    if len(argv)==1:
     self.assertEqual(30,timeout);self.assertEqual(b'sme-public-resident-graph-stage-consumer: PASS\n',kwargs['expected_stdout'])
    else:
     self.assertEqual(['zig','build','sme-package-consumer-build','-Doptimize=Debug','-j1','--summary','all'],argv)
     self.assertEqual(1800,timeout)
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}),mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',graph_stage=True)
   self.assertEqual(2,check.call_count);self.assertEqual('resident_graph_stage_owner',result['consumer_kind'])
   self.assertFalse(result['physical_audio']);self.assertFalse(result['full_product_release_qualified'])
   self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_graph_stage_consumer_rejects_every_other_profile_before_verify_or_spawn(self):
  for flag in ['runtime','legacy','envelope','bound','rebind','optional','stage']:
   with self.subTest(flag=flag),mock.patch.object(p,'verify') as verify,mock.patch.object(p.bounded,'run_check') as run,mock.patch.object(p.tempfile,'mkdtemp') as create:
    with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',graph_stage=True,**{flag:True})
    verify.assert_not_called();run.assert_not_called();create.assert_not_called()
 def test_graph_stage_compile_failure_retains_workspace_and_never_executes(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,assets=self.make_graph_stage_package(d)
    failed={'status':'failed','custody_unknown':unknown}
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',return_value=failed) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',graph_stage=True)
    self.assertEqual(1,run.call_count)
    retained=list(Path(d).glob('bugu-public-consumer-*'));self.assertEqual(1,len(retained))
    for asset,data in assets.items():self.assertEqual(data,(retained[0]/'public-runtime'/asset).read_text())
 def test_graph_stage_execute_failure_or_unknown_custody_retains_workspace(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,_=self.make_graph_stage_package(d)
    outcomes=[{'status':'passed','custody_unknown':False},{'status':'failed','custody_unknown':unknown,'expected_output_match':False}]
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',graph_stage=True)
    self.assertEqual(2,run.call_count)
    self.assertEqual(b'sme-public-resident-graph-stage-consumer: PASS\n',run.call_args.kwargs['expected_stdout'])
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_graph_stage_post_launch_exception_retains_workspace(self):
  for phase in ['compile','execute']:
   with self.subTest(phase=phase),tempfile.TemporaryDirectory() as d:
    package,_=self.make_graph_stage_package(d)
    outcomes=[OSError('synthetic spawn exception')] if phase=='compile' else [{'status':'passed','custody_unknown':False},OSError('synthetic execute exception')]
    with mock.patch.object(p,'verify',return_value={'source_commit':'c'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(OSError):p.consumer(package,'zig',graph_stage=True)
    self.assertEqual(1 if phase=='compile' else 2,run.call_count)
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_graph_stage_each_missing_asset_fails_before_launch_and_cleans_unused_workspace(self):
  for missing in ['graph-stage-plain-bank.hex','graph-stage-bank.hex','graph-stage-contract.json','GRAPH-STAGE-PROVENANCE.json']:
   with self.subTest(missing=missing),tempfile.TemporaryDirectory() as d:
    package,_=self.make_graph_stage_package(d)
    (package/'examples/public-runtime'/missing).unlink()
    with mock.patch.object(p,'verify',return_value={'source_commit':'d'*40}),mock.patch.object(p.bounded,'run_check') as run:
     with self.assertRaises(FileNotFoundError):p.consumer(package,'zig',graph_stage=True)
    run.assert_not_called();self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_graph_stage_cli_forwards_only_new_tail_selector(self):
  argv=['package_runtime.py','--out','/not-run/package','--compile-consumer','--resident-graph-stage-consumer','--zig','fake-zig']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'consumer',return_value={'synthetic':True}) as consumer,mock.patch('builtins.print'):
   p.main()
  consumer.assert_called_once_with(Path('/not-run/package'),'fake-zig',False,False,False,False,False,False,False,True)
 def test_graph_stage_cli_conflicting_stage_profile_rejects_before_verify_or_spawn(self):
  argv=['package_runtime.py','--out','/not-run/package','--compile-consumer','--resident-stage-consumer','--resident-graph-stage-consumer','--zig','fake-zig']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'verify') as verify,mock.patch.object(p.bounded,'run_check') as run,mock.patch.object(p.tempfile,'mkdtemp') as create:
   with self.assertRaises(ValueError):p.main()
  verify.assert_not_called();run.assert_not_called();create.assert_not_called()
 def test_owned_stream_export_opt_in_preserves_nine_samples_and_adds_four_assets(self):
  # Mock source/dependency reads only. This does not compile or execute a package.
  samples=['public_api_consumer.zig','public_legacy_consumer.zig','public_runtime_consumer.zig','public_policy_envelope_consumer.zig','public_bound_session_consumer.zig','public_resident_rebind_consumer.zig','public_optional_owner_consumer.zig','public_resident_stage_consumer.zig','public_resident_graph_stage_consumer.zig','public_owned_stream_stage_consumer.zig']
  assets=['bank.hex','PROVENANCE.json','rebind-bank.hex','REBIND-PROVENANCE.json','optional-bank.hex','optional-contract.json','OPTIONAL-PROVENANCE.json','stage-plain-bank.hex','STAGE-PROVENANCE.json','graph-stage-plain-bank.hex','graph-stage-bank.hex','graph-stage-contract.json','GRAPH-STAGE-PROVENANCE.json','owned-stream-stage-plain-bank.hex','owned-stream-stage-stream-bank.hex','owned-stream-stage-contract.json','OWNED-STREAM-STAGE-PROVENANCE.json']
  source={'src/bugu_audio.zig':b'// synthetic runtime source\n','tools/sme_compiler/stream_index.zig':b'// synthetic index\n','build_support/sme_steps.zig':b'// synthetic steps\n','LICENSE':b'synthetic root license\n','build.zig':b'fn addMiniaudio(module: anytype, target: anytype) void {}\nfn next() void {}\n'}
  for sample in samples:source['tests/fixtures/sme/'+sample]=('synthetic sample:'+sample).encode()
  for asset in assets:source['tests/fixtures/sme/public-runtime/'+asset]=('synthetic asset:'+asset).encode()
  with tempfile.TemporaryDirectory() as d:
   root=Path(d)/'source';out=Path(d)/'package';commit='a'*40;pin='d'*40
   def fake_git(path,*args):
    if path==root:
     if args==('status','--porcelain','--untracked-files=no'):return b''
     if args==('rev-parse','HEAD'):return (commit+'\n').encode()
     if len(args)==3 and args[:2]==('ls-tree',commit) and args[2].startswith('third_party/'):
      return ('160000 commit '+pin+'\t'+args[2]+'\n').encode()
    elif path.parent==root/'third_party' and path.name in ['miniaudio','ogg','opus']:
     if args==('rev-parse','HEAD'):return (pin+'\n').encode()
     if args==('ls-tree','-r',pin):return b'100644 blob licenseblob\tLICENSE\n100644 blob sourceblob\tstub.c\n'
     if args==('cat-file','blob','licenseblob'):return b'synthetic dependency license\n'
     if args==('cat-file','blob','sourceblob'):return b'/* synthetic C source */\n'
    raise AssertionError((path,args))
   with mock.patch.object(p,'git',side_effect=fake_git),mock.patch.object(p,'source_snapshot',return_value=(sorted(source),source.__getitem__)):
    manifest=p.export(root,out,owned_stream_stage=True)
   for sample in samples:self.assertEqual(source['tests/fixtures/sme/'+sample],(out/'examples'/sample).read_bytes())
   for asset in assets:self.assertEqual(source['tests/fixtures/sme/public-runtime/'+asset],(out/'examples/public-runtime'/asset).read_bytes())
   self.assertEqual(commit,manifest['source_commit']);self.assertEqual('not_qualified',manifest['release_status'])
   self.assertEqual(manifest,p.verify(out))
   source.update(self.scene_sources())
   scene_out=Path(d)/'scene-package'
   with mock.patch.object(p,'git',side_effect=fake_git),mock.patch.object(p,'source_snapshot',return_value=(sorted(source),source.__getitem__)):
    scene_manifest=p.export(root,scene_out,owned_scene_cycle=True)
   self.assertEqual(scene_manifest,p.verify(scene_out))
   self.assertEqual('bugu_scene_script',scene_manifest['owned_scene_cycle']['module'])
   self.assertIn(p.SCENE_MODULE_BUILD,(scene_out/'build.zig').read_text())
   self.assertIn('"examples"',(scene_out/'build.zig.zon').read_text())
   self.assertFalse((scene_out/'examples/public_owned_stream_stage_consumer.zig').exists())
   self.assertEqual(source[p.SCENE_HOST_SOURCE],(scene_out/'src/scene_script_host.zig').read_bytes())
   (scene_out/'examples/scene-cycle/main.zig').write_text('tampered')
   with self.assertRaises(ValueError):p.verify(scene_out)
   for missing in ['owned-stream-stage-plain-bank.hex','owned-stream-stage-stream-bank.hex','owned-stream-stage-contract.json','OWNED-STREAM-STAGE-PROVENANCE.json']:
    key='tests/fixtures/sme/public-runtime/'+missing
    saved=source.pop(key);incomplete=Path(d)/('missing-'+missing)
    try:
     with mock.patch.object(p,'git',side_effect=fake_git),mock.patch.object(p,'source_snapshot',return_value=(sorted(source),source.__getitem__)):
      with self.assertRaises(KeyError):p.export(root,incomplete,owned_stream_stage=True)
     self.assertFalse((incomplete/'manifest.json').exists())
    finally:source[key]=saved
 def make_owned_stream_stage_package(self,directory):
  # Synthetic selector assets only; not owned-stream generation or runtime evidence.
  package=Path(directory)/'package';package.mkdir()
  p.write(package,'manifest.json','{}')
  p.write(package,'examples/public_owned_stream_stage_consumer.zig','// owned-stream selector source\npub fn main() void {}')
  assets={'owned-stream-stage-plain-bank.hex':'0102','owned-stream-stage-stream-bank.hex':'0304','owned-stream-stage-contract.json':'{"schema":1}','OWNED-STREAM-STAGE-PROVENANCE.json':'{"source_commit_claim":"synthetic"}'}
  for asset,data in assets.items():p.write(package,'examples/public-runtime/'+asset,data)
  return package,assets
 def test_owned_stream_stage_consumer_copies_only_four_own_assets_and_requires_exact_marker(self):
  with tempfile.TemporaryDirectory() as d:
   package,assets=self.make_owned_stream_stage_package(d)
   def run(argv,cwd,env,timeout,**kwargs):
    self.assertEqual((package/'examples/public_owned_stream_stage_consumer.zig').read_bytes(),(cwd/'main.zig').read_bytes())
    self.assertEqual(set(assets),{path.name for path in (cwd/'public-runtime').iterdir()})
    for asset,data in assets.items():self.assertEqual(data,(cwd/'public-runtime'/asset).read_text())
    if len(argv)==1:
     self.assertEqual(120,timeout);self.assertEqual(b'sme-public-owned-stream-stage-consumer: PASS\n',kwargs['expected_stdout'])
    else:
     self.assertEqual(['zig','build','sme-package-consumer-build','-Doptimize=Debug','-j1','--summary','all'],argv)
     self.assertEqual(1800,timeout)
    return {'status':'passed','custody_unknown':False}
   with mock.patch.object(p,'verify',return_value={'source_commit':'a'*40}),mock.patch.object(p.bounded,'run_check',side_effect=run) as check:
    result=p.consumer(package,'zig',owned_stream_stage=True)
   self.assertEqual(2,check.call_count);self.assertEqual('owned_stream_stage',result['consumer_kind'])
   self.assertFalse(result['physical_audio']);self.assertFalse(result['full_product_release_qualified'])
   self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
   self.assertTrue(Path(result['evidence_workspace']).is_dir())
 def test_owned_stream_stage_consumer_rejects_every_other_profile_before_verify_or_spawn(self):
  for flag in ['runtime','legacy','envelope','bound','rebind','optional','stage','graph_stage']:
   with self.subTest(flag=flag),mock.patch.object(p,'verify') as verify,mock.patch.object(p.bounded,'run_check') as run,mock.patch.object(p.tempfile,'mkdtemp') as create:
    with self.assertRaises(ValueError):p.consumer(Path('/unused'),'zig',owned_stream_stage=True,**{flag:True})
    verify.assert_not_called();run.assert_not_called();create.assert_not_called()
 def test_owned_stream_stage_compile_failure_retains_workspace_and_never_executes(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,assets=self.make_owned_stream_stage_package(d)
    failed={'status':'failed','custody_unknown':unknown}
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',return_value=failed) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',owned_stream_stage=True)
    self.assertEqual(1,run.call_count)
    retained=list(Path(d).glob('bugu-public-consumer-*'));self.assertEqual(1,len(retained))
    for asset,data in assets.items():self.assertEqual(data,(retained[0]/'public-runtime'/asset).read_text())
 def test_owned_stream_stage_execute_failure_or_unknown_custody_retains_workspace(self):
  for unknown in [False,True]:
   with self.subTest(custody_unknown=unknown),tempfile.TemporaryDirectory() as d:
    package,_=self.make_owned_stream_stage_package(d)
    outcomes=[{'status':'passed','custody_unknown':False},{'status':'failed','custody_unknown':unknown,'expected_output_match':False}]
    with mock.patch.object(p,'verify',return_value={'source_commit':'b'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(RuntimeError):p.consumer(package,'zig',owned_stream_stage=True)
    self.assertEqual(2,run.call_count)
    self.assertEqual(b'sme-public-owned-stream-stage-consumer: PASS\n',run.call_args.kwargs['expected_stdout'])
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_owned_stream_stage_post_launch_exception_retains_workspace(self):
  for phase in ['compile','execute']:
   with self.subTest(phase=phase),tempfile.TemporaryDirectory() as d:
    package,_=self.make_owned_stream_stage_package(d)
    outcomes=[OSError('synthetic spawn exception')] if phase=='compile' else [{'status':'passed','custody_unknown':False},OSError('synthetic execute exception')]
    with mock.patch.object(p,'verify',return_value={'source_commit':'c'*40}),mock.patch.object(p.bounded,'run_check',side_effect=outcomes) as run:
     with self.assertRaises(OSError):p.consumer(package,'zig',owned_stream_stage=True)
    self.assertEqual(1 if phase=='compile' else 2,run.call_count)
    self.assertEqual(1,len(list(Path(d).glob('bugu-public-consumer-*'))))
 def test_owned_stream_stage_each_missing_asset_fails_before_launch_and_cleans_unused_workspace(self):
  for missing in ['owned-stream-stage-plain-bank.hex','owned-stream-stage-stream-bank.hex','owned-stream-stage-contract.json','OWNED-STREAM-STAGE-PROVENANCE.json']:
   with self.subTest(missing=missing),tempfile.TemporaryDirectory() as d:
    package,_=self.make_owned_stream_stage_package(d)
    (package/'examples/public-runtime'/missing).unlink()
    with mock.patch.object(p,'verify',return_value={'source_commit':'d'*40}),mock.patch.object(p.bounded,'run_check') as run:
     with self.assertRaises(FileNotFoundError):p.consumer(package,'zig',owned_stream_stage=True)
    run.assert_not_called();self.assertEqual([],list(Path(d).glob('bugu-public-consumer-*')))
 def test_owned_stream_stage_cli_forwards_only_new_tail_selector(self):
  argv=['package_runtime.py','--out','/not-run/package','--compile-consumer','--owned-stream-stage-consumer','--zig','fake-zig']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'consumer',return_value={'synthetic':True}) as consumer,mock.patch('builtins.print'):
   p.main()
  consumer.assert_called_once_with(Path('/not-run/package'),'fake-zig',False,False,False,False,False,False,False,False,owned_stream_stage=True)
 def test_owned_stream_stage_cli_conflicting_stage_profile_rejects_before_verify_or_spawn(self):
  argv=['package_runtime.py','--out','/not-run/package','--compile-consumer','--resident-stage-consumer','--owned-stream-stage-consumer','--zig','fake-zig']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'verify') as verify,mock.patch.object(p.bounded,'run_check') as run,mock.patch.object(p.tempfile,'mkdtemp') as create:
   with self.assertRaises(ValueError):p.main()
  verify.assert_not_called();run.assert_not_called();create.assert_not_called()
 def scene_sources(self):
  source=self.scene_project_sources();source.pop(p.SCENE_PROJECT_SOURCE)
  source[p.SCENE_MAIN_SOURCE]=b'const std = @import("std"); const audio = @import("bugu_audio"); const bundle=@import("sme-scene-bundle"); const runner=@import("sme-scene-bundle-runner");\n'
  source['examples/sme/owned-scene-cycle-v1/scene-script-v1.json']=b'{"schema":"bugu.sme.scene-cycle-script/v1"}\n'
  source['examples/sme/owned-scene-cycle-v1/schema-v1.json']=b'{"additionalProperties":false}\n'
  return source
 def test_scene_export_copies_shared_host_and_only_changes_public_aliases(self):
  source=self.scene_sources()
  with tempfile.TemporaryDirectory() as d:
   out=Path(d);result=p.export_scene_cycle(out,source.__getitem__)
   self.assertEqual(source[p.SCENE_HOST_SOURCE],(out/'src/scene_script_host.zig').read_bytes())
   expected=source[p.SCENE_MAIN_SOURCE]
   for old,new in p.SCENE_PUBLIC_ALIASES.items():expected=expected.replace(b'@import("'+old+b'")',b'@import("'+new+b'")')
   self.assertEqual(expected,(out/'examples/scene-cycle/main.zig').read_bytes())
   self.assertEqual(hashlib.sha256(expected).hexdigest(),result['consumer_export_sha256'])
   self.assertEqual(hashlib.sha256(source[p.SCENE_MAIN_SOURCE]).hexdigest(),result['consumer_source_sha256'])
   for filename in ('scene-script-v1.json','schema-v1.json'):
    self.assertEqual(source['examples/sme/owned-scene-cycle-v1/'+filename],(out/'examples/scene-cycle'/filename).read_bytes())
 def test_scene_scaffold_uses_only_public_modules_and_relative_dependency(self):
  with tempfile.TemporaryDirectory() as d:
   out=Path(d);p.export_scene_cycle(out,self.scene_sources().__getitem__)
   build=(out/'examples/scene-cycle/build.zig').read_text()
   self.assertIn('b.dependency("bugu",',build)
   self.assertEqual(['bugu_audio','bugu_scene_bundle','bugu_scene_runner'],p.re.findall(r'package.module\("([^"\n]+)"\)',build))
   self.assertNotIn('tests/',build);self.assertNotIn('sme-scene-script-host',build)
   zon=(out/'examples/scene-cycle/build.zig.zon').read_text()
   self.assertIn('.path="../.."',zon);self.assertNotIn('https:',zon)
   readme=(out/'examples/scene-cycle/README.md').read_text()
   self.assertIn('separate from source export/build',readme)
   self.assertIn('Do not build inside or modify the verified package',readme)
   self.assertIn('--cache-dir ../scene-local-cache --global-cache-dir ../scene-global-cache --prefix ../scene-install',readme)
 def test_scene_export_rejects_changed_import_contract_before_writing(self):
  for invalid in (b'pub fn main() void {}',p.SCENE_IMPORT_OLD+b' '+p.SCENE_IMPORT_OLD,self.scene_sources()[p.SCENE_MAIN_SOURCE]+b'const x=@import("../tests/private.zig");',self.scene_sources()[p.SCENE_MAIN_SOURCE]+b'const data=@embedFile("private");'):
   source=self.scene_sources();source[p.SCENE_MAIN_SOURCE]=invalid
   with tempfile.TemporaryDirectory() as d:
    with self.assertRaises(ValueError):p.export_scene_cycle(Path(d),source.__getitem__)
    self.assertEqual([],list(Path(d).iterdir()))
 def test_scene_export_missing_committed_input_never_writes_feature(self):
  for missing in self.scene_sources():
   source=self.scene_sources();source.pop(missing)
   with tempfile.TemporaryDirectory() as d:
    with self.assertRaises(KeyError):p.export_scene_cycle(Path(d),source.__getitem__)
    self.assertEqual([],list(Path(d).iterdir()))
 def test_scene_cli_rejects_compile_consumer_before_any_io(self):
  argv=['package_runtime.py','--out','/not-run/package','--owned-scene-cycle','--compile-consumer']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'consumer') as consumer,mock.patch.object(p,'verify') as verify,mock.patch.object(p,'export') as export:
   with self.assertRaises(ValueError):p.main()
  consumer.assert_not_called();verify.assert_not_called();export.assert_not_called()
 def test_scene_cli_export_forwards_opt_in_without_execution(self):
  out=Path(p.__file__).resolve().parents[2]/'zig-out/sme-package/mock-scene-only'
  argv=['package_runtime.py','--out',str(out),'--owned-scene-cycle']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'export',return_value={'profile':'runtime-source-preview','files':[]}) as export,mock.patch.object(p,'consumer') as consumer,mock.patch('builtins.print'):
   p.main()
  export.assert_called_once_with(Path(p.__file__).resolve().parents[2],out,owned_scene_cycle=True)
  consumer.assert_not_called()
 def scene_project_sources(self):
  return {
   p.SCENE_HOST_SOURCE:b'const audio = @import("bugu_audio");\n',
   p.SCENE_BUNDLE_SOURCE:b'const audio = @import("bugu_audio"); const host = @import("sme-scene-script-host");\n',
   p.SCENE_RUNNER_SOURCE:b'const audio = @import("bugu_audio"); const bundle = @import("sme-scene-bundle"); const host = @import("sme-scene-script-host");\n',
   p.SCENE_PROJECT_SOURCE:b'const std = @import("std"); const runner = @import("sme-scene-bundle-runner");\n',
  }
 def test_scene_project_copies_exact_sources_with_only_public_aliases(self):
  source=self.scene_project_sources()
  with tempfile.TemporaryDirectory() as d:
   out=Path(d); result=p.export_scene_project(out,source.__getitem__)
   self.assertFalse(result['executes'])
   for row in result['sources']:
    expected=source[row['source']]
    for old,new in p.SCENE_PUBLIC_ALIASES.items():expected=expected.replace(b'@import("'+old+b'")',b'@import("'+new+b'")')
    self.assertEqual(expected,(out/row['destination']).read_bytes())
    self.assertEqual(hashlib.sha256(expected).hexdigest(),row['export_sha256'])
 def test_scene_project_external_build_has_no_source_backreferences(self):
  with tempfile.TemporaryDirectory() as d:
   out=Path(d);p.export_scene_project(out,self.scene_project_sources().__getitem__)
   build=(out/'examples/scene-project/build.zig').read_text()
   self.assertIn('b.dependency("bugu",',build)
   self.assertEqual(['bugu_audio','bugu_scene_script','bugu_scene_bundle','bugu_scene_runner'],p.re.findall(r'package.module\("([^"\n]+)"\)',build))
   self.assertNotIn('tests/',build);self.assertNotIn('examples/sme',build)
   self.assertIn('.path="../.."',(out/'examples/scene-project/build.zig.zon').read_text())
 def test_scene_project_private_imports_reject_before_feature_writes(self):
  for field in self.scene_project_sources():
   source=self.scene_project_sources();source[field]+=b'const private=@import("../../tests/private.zig");'
   with tempfile.TemporaryDirectory() as d:
    with self.assertRaises(ValueError):p.export_scene_project(Path(d),source.__getitem__)
    self.assertEqual([],list(Path(d).iterdir()))
 def test_scene_project_external_inputs_reject_before_feature_writes(self):
  for token in (b'@embedFile("secret")',b'@cImport({})',b'@import( "private.zig" )',b'@import("x" ++ ".zig")'):
   source=self.scene_project_sources();source[p.SCENE_RUNNER_SOURCE]+=token
   with tempfile.TemporaryDirectory() as d:
    with self.assertRaises(ValueError):p.export_scene_project(Path(d),source.__getitem__)
    self.assertEqual([],list(Path(d).iterdir()))
 def test_scene_project_missing_source_rejects_before_feature_writes(self):
  for field in self.scene_project_sources():
   source=self.scene_project_sources();source.pop(field)
   with tempfile.TemporaryDirectory() as d:
    with self.assertRaises(KeyError):p.export_scene_project(Path(d),source.__getitem__)
    self.assertEqual([],list(Path(d).iterdir()))
 def test_scene_project_cli_rejects_execution_and_conflicting_profiles(self):
  for flags in (['--compile-consumer'],['--owned-scene-cycle']):
   argv=['package_runtime.py','--out','/not-run/package','--scene-project']+flags
   with mock.patch('sys.argv',argv),mock.patch.object(p,'consumer') as consumer,mock.patch.object(p,'verify') as verify,mock.patch.object(p,'export') as export:
    with self.assertRaises(ValueError):p.main()
   consumer.assert_not_called();verify.assert_not_called();export.assert_not_called()
 def test_scene_project_cli_forwards_export_only(self):
  out=Path(p.__file__).resolve().parents[2]/'zig-out/sme-package/mock-project-only'
  argv=['package_runtime.py','--out',str(out),'--scene-project']
  with mock.patch('sys.argv',argv),mock.patch.object(p,'export',return_value={'profile':'runtime-source-preview','files':[]}) as export,mock.patch.object(p,'consumer') as consumer,mock.patch('builtins.print'):
   p.main()
  export.assert_called_once_with(Path(p.__file__).resolve().parents[2],out,scene_project=True)
  consumer.assert_not_called()
if __name__=='__main__':unittest.main()
