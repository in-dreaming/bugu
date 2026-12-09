import importlib.util
import json
import hashlib
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import subprocess

spec = importlib.util.spec_from_file_location('validate', Path(__file__).with_name('validate.py'))
v = importlib.util.module_from_spec(spec)
spec.loader.exec_module(v)

class ValidationTests(unittest.TestCase):
    def setUp(self):
        registration = mock.patch.object(v,'registration_matches',return_value=True)
        registration.start();self.addCleanup(registration.stop)
        self.manifest, self.digest = v.load_manifest(Path(__file__).with_name('validation_manifest.json'))
    def test_serial_build_and_low_disk_never_launch(self):
        self.assertIn('-j1',v.command('zig','sme-contract','Debug'))
        with mock.patch.object(v.shutil,'disk_usage',return_value=mock.Mock(free=v.MIN_FREE_BYTES-1)), mock.patch.object(v.subprocess,'Popen') as spawn:
            result=v.run_check(['fake','build'],'.',{},1)
        spawn.assert_not_called()
        self.assertEqual('failed',result['status'])
        self.assertEqual('insufficient_disk_before_launch',result['reason'])
        self.assertFalse(result['process_started'])
    def test_unknown_disk_never_launches_and_stops_next_target(self):
        with mock.patch.object(v.shutil,'disk_usage',side_effect=OSError('unavailable')), mock.patch.object(v.subprocess,'Popen') as spawn:
            result=v.run_check(['fake','build'],'.',{},1)
        spawn.assert_not_called()
        self.assertEqual('disk_preflight_unavailable',result['reason'])
        runner=mock.Mock(return_value=result)
        with tempfile.TemporaryDirectory() as t:
            revision=mock.Mock(returncode=0,stdout='a'*40);clean=mock.Mock(returncode=0,stdout='')
            with mock.patch.object(v.subprocess,'run',side_effect=[revision,clean,revision,clean,revision,clean]), mock.patch.object(v,'run_check',return_value={'status':'passed'}), mock.patch.object(v,'output_directory',return_value=Path(t)):
                self.assertEqual(1,v.main([],runner))
        self.assertEqual(1,runner.call_count)
    def test_low_disk_stops_next_target(self):
        runner=mock.Mock(return_value={'status':'failed','reason':'insufficient_disk_before_launch','custody_unknown':False})
        with tempfile.TemporaryDirectory() as t:
            revision=mock.Mock(returncode=0,stdout='a'*40);clean=mock.Mock(returncode=0,stdout='')
            with mock.patch.object(v.subprocess,'run',side_effect=[revision,clean,revision,clean,revision,clean]), mock.patch.object(v,'run_check',return_value={'status':'passed'}), mock.patch.object(v,'output_directory',return_value=Path(t)):
                self.assertEqual(1,v.main([],runner))
        self.assertEqual(1,runner.call_count)
    def test_original_requirements_not_erased(self):
        self.assertEqual(27, len(self.manifest['tasks']))
        results = [dict(target=x, status='passed') for x in self.manifest['profiles']['cloud-unit']['targets']]
        report = v.assemble(self.manifest, self.digest, results, 'a'*40, 'Debug')
        self.assertEqual('passed', report['bounded_profile_status'])
        self.assertEqual('not_qualified', report['release_status'])
        self.assertFalse(any(x['status']=='passed' for x in report['tasks'].values()))
    def test_missing_and_failed_commands_never_pass(self):
        results = [dict(target=x, status='passed') for x in self.manifest['profiles']['cloud-unit']['targets']]
        self.assertEqual('failed', v.assemble(self.manifest,self.digest,results[:-1],'a'*40,'Debug')['bounded_profile_status'])
        results[0]['status']='failed'
        self.assertEqual('failed', v.assemble(self.manifest,self.digest,results,'a'*40,'Debug')['bounded_profile_status'])
    def test_no_environment_leaks_or_recording_optins(self):
        env=v.child_environment({'PATH':'ok','SECRET':'private','GITHUB_TOKEN':'private','SME_LIVE_SEMANTIC_MODE':'record','SME_DEVICE_STABILITY_MODE':'system'})
        self.assertEqual({'PATH':'ok'},env)
    def test_no_shell_target_or_output_escape(self):
        for name in ['test;echo secret','../x','sme-X','sme-test\nother']:
            with self.assertRaises(ValueError):v.command('zig',name,'Debug')
        with tempfile.TemporaryDirectory() as t:
            root=Path(t)
            for out in ['/tmp/private','zig-out/sme-validation/../../outside','other']:
                with self.assertRaises(ValueError):v.output_directory(root,out)
            self.assertEqual(root/'zig-out/sme-validation/ok',v.output_directory(root,'zig-out/sme-validation/ok'))
    def test_failed_command_has_no_private_output(self):
        with tempfile.TemporaryDirectory() as t:
            result=v.run_check([sys.executable,'-c',"print('/home/private SECRET');raise SystemExit(7)"],t,v.child_environment(os.environ),10)
        self.assertEqual('failed',result['status']);self.assertEqual(7,result['exit_code'])
        self.assertNotIn('private',json.dumps(result));self.assertNotIn('SECRET',json.dumps(result))
    def test_timeout_owned_command_fails(self):
        with tempfile.TemporaryDirectory() as t:
            result=v.run_check([sys.executable,'-c','import time;time.sleep(10)'],t,v.child_environment(os.environ),0.05)
        self.assertTrue(result['timeout']);self.assertEqual('failed',result['status'])
    def test_expected_tool_version_is_exact(self):
        with tempfile.TemporaryDirectory() as t:
            good=v.run_check([sys.executable,'-c',"print('0.16.0')"],t,v.child_environment(os.environ),10,expected_stdout=b'0.16.0\n')
            bad=v.run_check([sys.executable,'-c',"print('0.16.1')"],t,v.child_environment(os.environ),10,expected_stdout=b'0.16.0\n')
        self.assertEqual('passed',good['status']);self.assertEqual('failed',bad['status'])
    def test_output_limit_is_failed_and_reaped(self):
        with tempfile.TemporaryDirectory() as t:
            r=v.run_check([sys.executable,'-c',"import sys;sys.stdout.buffer.write(b'x'*(9*1024*1024))"],t,v.child_environment(os.environ),10)
        self.assertEqual('failed',r['status']);self.assertTrue(r['output_limit'])
        self.assertTrue(r['child_reaped']);self.assertTrue(r['reader_joined'])
    def test_unreaped_child_is_unknown_and_terminal(self):
        process=mock.Mock(pid=123456789,returncode=None)
        process.stdout.read.return_value=b''
        process.wait.side_effect=subprocess.TimeoutExpired('fake',0)
        with mock.patch.object(v.subprocess,'Popen',return_value=process), mock.patch.object(v.os,'killpg',side_effect=OSError('denied'),create=True), mock.patch.object(v.subprocess,'run',return_value=mock.Mock(returncode=1)):
            r=v.run_check(['fake'],'.',{},0.01)
        self.assertEqual('failed',r['status']);self.assertTrue(r['custody_unknown'])
        self.assertFalse(r['child_reaped']);self.assertTrue(r['reader_joined'])
        self.assertTrue(all('timeout' in c.kwargs for c in process.wait.call_args_list))
    def test_post_spawn_wait_error_is_unknown_not_unavailable(self):
        process=mock.Mock(pid=123456789,returncode=None)
        process.stdout.read.return_value=b''
        process.wait.side_effect=OSError('wait failed')
        with mock.patch.object(v.subprocess,'Popen',return_value=process):
            r=v.run_check(['fake'],'.',{},1)
        self.assertTrue(r['custody_unknown']);self.assertEqual('failed',r['status'])
        self.assertEqual('post_spawn_supervision_failed',r['reason'])
    def test_post_spawn_reader_start_error_is_unknown(self):
        process=mock.Mock(pid=123456789,returncode=None)
        with mock.patch.object(v.subprocess,'Popen',return_value=process), mock.patch.object(v.threading.Thread,'start',side_effect=RuntimeError('thread unavailable')):
            r=v.run_check(['fake'],'.',{},1)
        self.assertTrue(r['custody_unknown']);self.assertEqual('failed',r['status'])
    def test_wrapper_does_not_launch_next_target_after_unknown_custody(self):
        runner=mock.Mock(return_value={'status':'failed','custody_unknown':True})
        with tempfile.TemporaryDirectory() as t:
            revision=mock.Mock(returncode=0,stdout='a'*40)
            clean=mock.Mock(returncode=0,stdout='')
            with mock.patch.object(v.subprocess,'run',side_effect=[revision,clean,revision,clean,revision,clean]), mock.patch.object(v,'run_check',return_value={'status':'passed'}), mock.patch.object(v,'output_directory',return_value=Path(t)):
                self.assertEqual(1,v.main([],runner))
        self.assertEqual(1,runner.call_count)
    def test_unavailable_source_rejected_before_launch(self):
        runner=mock.Mock()
        with tempfile.TemporaryDirectory() as t:
            with mock.patch.object(v.subprocess,'run',return_value=mock.Mock(returncode=1,stdout='')), mock.patch.object(v,'output_directory',return_value=Path(t)):
                with self.assertRaises(ValueError):v.main([],runner)
        runner.assert_not_called()
    def test_source_changed_never_qualifies_green_targets(self):
        runner=mock.Mock(return_value={'status':'passed'})
        calls=[mock.Mock(returncode=0,stdout='a'*40),mock.Mock(returncode=0,stdout='')]
        count=len(self.manifest['profiles']['cloud-unit']['targets'])
        calls += [x for _ in range(count+1) for x in [mock.Mock(returncode=0,stdout='b'*40),mock.Mock(returncode=0,stdout='')]]
        with tempfile.TemporaryDirectory() as t:
            with mock.patch.object(v.subprocess,'run',side_effect=calls), mock.patch.object(v,'run_check',return_value={'status':'passed'}), mock.patch.object(v,'output_directory',return_value=Path(t)):
                self.assertEqual(1,v.main([],runner))
            report=json.loads((Path(t)/'report.json').read_text())
            self.assertFalse(report['source_unchanged'])
            self.assertEqual('failed',report['bounded_profile_status'])
    def test_registered_fragments_reject_untracked_changed_and_symlink(self):
        with tempfile.TemporaryDirectory() as t:
            root=Path(t);folder=root/'build_support/sme_tasks';folder.mkdir(parents=True)
            file=folder/'task-001.zon';file.write_bytes(b'.{}')
            digest=hashlib.sha1(b'blob 3\0.{}').hexdigest()
            tree=('100644 blob '+digest+'\tbuild_support/sme_tasks/task-001.zon\0').encode()
            self.assertTrue(v.registered_tree_matches(root,tree))
            extra=folder/'untracked.zon';extra.write_bytes(b'.{}')
            self.assertFalse(v.registered_tree_matches(root,tree));extra.unlink()
            file.write_bytes(b'bad');self.assertFalse(v.registered_tree_matches(root,tree))
            if os.name == 'posix':
                file.unlink();outside=root/'outside';outside.write_bytes(b'.{}');file.symlink_to(outside)
                self.assertFalse(v.registered_tree_matches(root,tree))
    def test_manual_workflow_does_not_trigger_external_compute_on_push(self):
        workflow=(Path(__file__).resolve().parents[2]/'.github/workflows/sme-validation.yml').read_text()
        self.assertIn('  workflow_dispatch:',workflow)
        self.assertNotIn('  push:',workflow)
        self.assertNotIn('  pull_request:',workflow)
        self.assertIn('retention-days: 14',workflow)
        self.assertIn('GIT_CONFIG_KEY_0: core.autocrlf',workflow)
        self.assertIn("GIT_CONFIG_VALUE_0: 'false'",workflow)
    @unittest.skipIf(os.name != 'posix', 'symlink test requires POSIX fixture')
    def test_atomic_report_does_not_follow_file_symlink(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);outside=root/'private';outside.write_text('unchanged')
            out=root/'out';out.mkdir();(out/'report.json').symlink_to(outside)
            v.write_report(out, {'status':'failed'})
            self.assertEqual('unchanged',outside.read_text())
            self.assertFalse((out/'report.json').is_symlink())
            self.assertEqual({'status':'failed'},json.loads((out/'report.json').read_text()))
    def test_manifest_missing_requirement_rejected(self):
        value=json.loads(json.dumps(self.manifest));del value['tasks']['TASK-022']
        with tempfile.TemporaryDirectory() as t:
            p=Path(t)/'m.json';p.write_text(json.dumps(value))
            with self.assertRaises(ValueError):v.load_manifest(p)

if __name__=='__main__':unittest.main()
