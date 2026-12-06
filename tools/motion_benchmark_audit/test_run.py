import importlib.util
import json
import os
import pathlib
import signal
import subprocess
import sys
import tempfile
import time
import unittest

MODULE = pathlib.Path(__file__).with_name('run.py')
spec = importlib.util.spec_from_file_location('motion_audit_runner', MODULE)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)

class AuditRunnerTests(unittest.TestCase):
    def test_paths_are_absolute_under_tmp_and_resolve_aliases(self):
        with tempfile.TemporaryDirectory(prefix='audit fixtures ', dir='/tmp') as folder:
            output = pathlib.Path(folder) / 'new report.json'
            self.assertEqual(runner.export_path(str(output)), output.resolve())
            for bad in ['relative.json', '/Users/audit.json', str(output.with_suffix('.txt'))]:
                with self.assertRaises(ValueError): runner.export_path(bad)
            output.write_text('original')
            with self.assertRaises(ValueError): runner.export_path(str(output))
            link = output.with_name('link.json'); link.symlink_to(output)
            with self.assertRaises(ValueError): runner.export_path(str(link))

    def test_atomic_publication_does_not_replace_existing_data_or_symlink(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output = pathlib.Path(folder) / 'report.json'
            runner.publish_new(output, b'first')
            with self.assertRaises(FileExistsError): runner.publish_new(output, b'second')
            self.assertEqual(output.read_bytes(), b'first')
            link = output.with_name('link.json'); link.symlink_to(output)
            with self.assertRaises(FileExistsError): runner.publish_new(link, b'third')
            self.assertEqual(output.read_bytes(), b'first')

    def test_overall_deadline_caps_every_child(self):
        self.assertEqual(runner.remaining(120, 300, 250), 50)
        self.assertEqual(runner.remaining(120, 300, 1), 120)
        for now in [300, 301, float('nan')]:
            with self.assertRaises(ValueError): runner.remaining(120, 300, now)

    def test_timeout_reaps_own_child_group(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            pid = pathlib.Path(folder) / 'pid'
            code = 'import os,time,pathlib; pathlib.Path('+repr(str(pid))+').write_text(str(os.getpid())); time.sleep(30)'
            with self.assertRaises(subprocess.TimeoutExpired): runner.run_bounded([sys.executable, '-B', '-c', code], 0.5)
            process = int(pid.read_text())
            with self.assertRaises(ProcessLookupError): os.kill(process, 0)

    def test_runner_failure_has_finite_partial_evidence(self):
        report = runner.failure_report('compiler timeout', {'fixture': 'yes'}, 1.5)
        self.assertFalse(report['complete']); self.assertFalse(report['accepted'])
        self.assertEqual(report['completedClips'], 0)
        self.assertEqual(json.loads(json.dumps(report, allow_nan=False)), report)

    def test_timeout_stops_descendant_work_and_success_returns_output(self):
        success = runner.run_bounded([sys.executable, '-B', '-c', 'print("fixture")'], 2)
        self.assertEqual(success.returncode, 0); self.assertEqual(success.stdout.strip(), 'fixture')
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            marker = pathlib.Path(folder) / 'orphan-work'
            child = 'import pathlib,time; time.sleep(1); pathlib.Path('+repr(str(marker))+').write_text("orphan")'
            parent = 'import subprocess,sys,time; subprocess.Popen([sys.executable,"-B","-c",'+repr(child)+']); time.sleep(30)'
            with self.assertRaises(subprocess.TimeoutExpired): runner.run_bounded([sys.executable, '-B', '-c', parent], 0.3)
            time.sleep(1.1)
            self.assertFalse(marker.exists(), 'Timed-out descendant must not continue work')

    def test_hard_stop_does_not_invent_a_zero_progress_measurement(self):
        report = runner.failure_report('hard timeout', {}, 180, started=True)
        self.assertIsNone(report['completedClips']); self.assertFalse(report['progressKnown'])
        self.assertFalse(report['accepted'])

    def test_sigterm_of_runner_reaps_active_audit_child(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            folder = pathlib.Path(folder); pidfile = folder/'pid'; marker = folder/'orphan'
            child = 'import os,pathlib,time; pathlib.Path('+repr(str(pidfile))+').write_text(str(os.getpid())); time.sleep(0.8); pathlib.Path('+repr(str(marker))+').write_text("orphan"); time.sleep(5)'
            parent = 'import importlib.util,sys; s=importlib.util.spec_from_file_location("r",'+repr(str(MODULE))+'); r=importlib.util.module_from_spec(s); s.loader.exec_module(r); getattr(r,"install_stop_handlers",lambda:None)(); r.run_bounded([sys.executable,"-B","-c",'+repr(child)+'],10)'
            process = subprocess.Popen([sys.executable,'-B','-c',parent], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            child_pid = None
            try:
                deadline = time.monotonic()+2
                while not pidfile.exists() and time.monotonic()<deadline: time.sleep(0.01)
                child_pid = int(pidfile.read_text()); process.send_signal(signal.SIGTERM)
                process.communicate(timeout=3); time.sleep(0.9)
                self.assertFalse(marker.exists(), 'SIGTERM left audit child running')
            finally:
                if process.poll() is None: process.kill(); process.communicate()
                if child_pid:
                    try: os.kill(child_pid,signal.SIGKILL)
                    except ProcessLookupError: pass

    def test_failed_summary_cannot_leave_authoritative_acceptance(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output = pathlib.Path(folder)/'report.json'
            def publication(path, data, before_commit=None):
                if str(path).endswith('.summary.txt'): raise OSError('injected summary failure')
                return runner.publish_new(path,data,before_commit=before_commit)
            result = runner.finalize_report(output,dict(complete=True,accepted=True,completedClips=3840,panels=[]),0,300,clock=lambda:10,publisher=publication)
            self.assertFalse(result)
            final = json.loads(output.read_text()); self.assertFalse(final['accepted'])
            self.assertIn('summary failure',final['reason'])
            self.assertTrue((pathlib.Path(folder)/final['evidenceFilename']).is_file())

    def test_export_duration_is_in_deadline_and_receipt(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output = pathlib.Path(folder)/'report.json'; now=[1.0]
            def slow(path,data,before_commit=None):
                now[0]+=2
                return runner.publish_new(path,data,before_commit=before_commit)
            result = runner.finalize_report(output,dict(complete=True,accepted=True,completedClips=3840,panels=[]),0,5,clock=lambda:now[0],publisher=slow)
            self.assertFalse(result); self.assertFalse(json.loads(output.read_text())['accepted'])
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output=pathlib.Path(folder)/'report.json'; now=[1.0]
            def fast(path,data,before_commit=None):
                now[0]+=0.1
                return runner.publish_new(path,data,before_commit=before_commit)
            self.assertTrue(runner.finalize_report(output,dict(complete=True,accepted=True,completedClips=3840,panels=[]),0,300,clock=lambda:now[0],publisher=fast))
            final=json.loads(output.read_text()); self.assertTrue(final['accepted'])
            self.assertGreater(final['elapsedBeforeCommitSeconds'],1)
            evidence=json.loads((pathlib.Path(folder)/final['evidenceFilename']).read_text())
            self.assertTrue(evidence['checksPassed']); self.assertNotIn('accepted',evidence)

    def test_deadline_after_commit_withdraws_only_owned_provisional_receipt(self):
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output=pathlib.Path(folder)/'report.json'; now=[1.0]
            def delayed_commit(path,data,before_commit=None):
                identity=runner.publish_new(path,data,before_commit=before_commit)
                if pathlib.Path(path)==output: now[0]=301
                return identity
            self.assertFalse(runner.finalize_report(output,dict(complete=True,accepted=True,completedClips=3840,panels=[]),0,300,clock=lambda:now[0],publisher=delayed_commit))
            self.assertFalse(json.loads(output.read_text())['accepted'])
            self.assertTrue(list(pathlib.Path(folder).glob('.uncommitted-*.json')))
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output=pathlib.Path(folder)/'report.json'; output.write_text('original')
            self.assertFalse(runner.finalize_report(output,dict(complete=True,accepted=True,completedClips=3840),0,300,clock=lambda:1))
            self.assertEqual(output.read_text(),'original')

if __name__ == '__main__': unittest.main()
