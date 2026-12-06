import importlib.util,pathlib,unittest
HERE=pathlib.Path(__file__).resolve().parent

def runner():
    path=HERE/'run.py'
    if not path.exists():return None
    spec=importlib.util.spec_from_file_location('head_fit_runner',path)
    value=importlib.util.module_from_spec(spec);spec.loader.exec_module(value);return value

class AdapterTests(unittest.TestCase):
    def test_frozen_readout_extraction_rejects_missing_and_duplicate_marker(self):
        r=runner();self.assertIsNotNone(r,'New host adapter absent')
        prefix='import Foundation\nstruct A {}\n';marker='\nnonisolated struct MotionTrainingState:'
        self.assertEqual(r.frozen.extract_readout(prefix+marker+' Codable {}'),prefix)
        for value in [prefix,prefix+marker+marker]:
            with self.assertRaises(ValueError):r.frozen.extract_readout(value)


class RunnerTests(unittest.TestCase):
    def test_protected_file_mutation_is_detected(self):
        import tempfile
        r=runner();self.assertTrue(callable(getattr(r,'protected_snapshot',None)),'Preservation inventory absent')
        with tempfile.TemporaryDirectory(dir='/tmp') as directory:
            root=pathlib.Path(directory);path=root/'old.json';path.write_text('old')
            before=r.protected_snapshot([root]);path.write_text('changed')
            self.assertNotEqual(before,r.protected_snapshot([root]))
    def test_failed_export_or_archive_cannot_leave_acceptance(self):
        import tempfile,json,errno
        from unittest import mock
        r=runner();self.assertTrue(callable(getattr(r,'finalize_report',None)),'New closing receipt absent')
        for mode in ['summary','late','archive']:
            with tempfile.TemporaryDirectory(dir='/tmp') as directory:
                output=pathlib.Path(directory)/'report.json';now=[0.0];link=r.audit.os.link
                def publish(path,data,before_commit=None):
                    if mode=='summary' and str(path).endswith('.summary.txt'):raise OSError('fixture summary failure')
                    identity=r.audit.publish_new(path,data,before_commit)
                    if pathlib.Path(path)==output:now[0]=11
                    return identity
                def fault(source,destination,*args,**kwargs):
                    if mode=='archive' and pathlib.Path(destination).name.startswith('.uncommitted-'):raise OSError(errno.ENOSPC,'archive fixture')
                    return link(source,destination,*args,**kwargs)
                with mock.patch.object(r.audit.os,'link',side_effect=fault):
                    self.assertFalse(r.finalize_report(output,dict(complete=True,checksPassed=True,deviceAdmitted=False,completedFits=6),0,10,clock=lambda:now[0],publisher=publish))
                self.assertFalse(json.loads(output.read_text())['accepted'])
    def test_invalid_completion_and_device_flag_are_rejected(self):
        r=runner();self.assertTrue(callable(getattr(r,'validate_report',None)))
        for report in [{},dict(complete=True,checksPassed=True,deviceAdmitted=True,completedFits=6)]:
            with self.assertRaises(ValueError):r.validate_report(report,pathlib.Path('/tmp'))
    def test_child_group_timeout_is_reaped(self):
        import tempfile,subprocess,time
        r=runner()
        with tempfile.TemporaryDirectory(dir='/tmp') as directory:
            path=pathlib.Path(directory)/'pid'
            code='import subprocess,time,pathlib;p=subprocess.Popen(["/bin/sleep","30"]);pathlib.Path('+repr(str(path))+').write_text(str(p.pid));time.sleep(30)'
            with self.assertRaises(subprocess.TimeoutExpired):r.audit.run_bounded(['/usr/bin/python3','-c',code],.5)
            time.sleep(.05);pid=path.read_text();state=subprocess.run(['ps','-p',pid,'-o','stat='],capture_output=True,text=True)
            self.assertTrue(state.returncode!=0 or state.stdout.strip().startswith('Z'))

class VerifierTests(unittest.TestCase):
    def test_independent_optimum_and_forged_gap_rejected(self):
        import math,copy
        r=runner();self.assertIsNotNone(getattr(r,'verifier',None),'Independent verifier absent')
        v=r.verifier;rows=[[float(j==i%4) for j in range(4)] for i in range(256)];labels=[i%4 for i in range(256)]
        weights=[]
        for c in range(4):weights += [8*math.sqrt(3)/4 if c==j else -8/(4*math.sqrt(3)) for j in range(4)]+[0]
        head=dict(width=4,weights=weights);e=v.calculate(head,rows,labels)
        self.assertAlmostEqual(e['score']['meanCE'],.029164370880306496,places=12)
        self.assertLess(abs(e['gapRaw']),1e-12);v.check_evaluation(e,head,rows,labels)
        self.assertTrue(callable(getattr(v,'moments',None)),'Independent moments absent')
        expected=dict(count=256,mean=[.25]*4,variance=[.1875]*4,meanVariance=.1875)
        v.numeric_equal(v.moments(rows),expected,'Independent normalized moments')
        bad=copy.deepcopy(e);bad['gapRaw']=.1
        with self.assertRaises(ValueError):v.check_evaluation(bad,head,rows,labels)
        with self.assertRaises(ValueError):v.verify_study({},pathlib.Path('/tmp'))


class MoreBoundaryTests(unittest.TestCase):
    def test_signal_interruption_reaps_worker_and_second_claim_refused(self):
        import tempfile,subprocess,time
        r=runner()
        with tempfile.TemporaryDirectory(dir='/tmp') as directory:
            folder=pathlib.Path(directory);pidpath=folder/'pid';script=folder/'interrupt_fixture.py'
            script.write_text('import importlib.util,pathlib\ns=importlib.util.spec_from_file_location("r",'+repr(str(HERE/'run.py'))+');r=importlib.util.module_from_spec(s);s.loader.exec_module(r)\nr.audit.install_stop_handlers()\nr.audit.run_bounded(["/usr/bin/python3","-c",'+repr('import os,pathlib,time;pathlib.Path('+repr(str(pidpath))+').write_text(str(os.getpid()));time.sleep(30)')+'],30)\n')
            parent=subprocess.Popen(['/usr/bin/python3','-B',str(script)],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            try:
                deadline=time.monotonic()+3
                while not pidpath.exists() and time.monotonic()<deadline:time.sleep(.02)
                if not pidpath.exists():
                    if parent.poll() is None:parent.terminate()
                    _,errors=parent.communicate(timeout=3)
                    self.fail('Worker not ready: '+errors.decode()[-1800:])
                parent.terminate();parent.communicate(timeout=3)
                child=pidpath.read_text();state=subprocess.run(['ps','-p',child,'-o','stat='],capture_output=True,text=True)
                self.assertTrue(state.returncode!=0 or state.stdout.strip().startswith('Z'))
            finally:
                if parent.poll() is None:parent.kill()
                parent.communicate()
            claim=folder/'claim.json';r.frozen.claim_once(claim,dict(fixture=True))
            with self.assertRaises(FileExistsError):r.frozen.claim_once(claim,dict(fixture=False))
    def test_existing_receipt_never_overwritten(self):
        import tempfile
        r=runner()
        with tempfile.TemporaryDirectory(dir='/tmp') as directory:
            path=pathlib.Path(directory)/'report.json';path.write_text('protected bytes')
            self.assertFalse(r.finalize_report(path,dict(complete=True,checksPassed=True,deviceAdmitted=False),0,10,clock=lambda:0))
            self.assertEqual(path.read_text(),'protected bytes')


class EndToEndExportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        import tempfile,subprocess
        cls.temporary=tempfile.TemporaryDirectory(dir='/tmp');cls.addClassCleanup(cls.temporary.cleanup)
        cls.folder=pathlib.Path(cls.temporary.name);cls.export=cls.folder/'export'
        cls.r=runner();helped=subprocess.run(['/usr/bin/python3','-B',str(HERE/'run.py'),'--help'],capture_output=True,text=True)
        cls.unavailable='--fixture-output' not in helped.stdout
        if cls.unavailable:return
        run=subprocess.run(['/usr/bin/python3','-B',str(HERE/'run.py'),'--self-test','--fixture-output',str(cls.export)],capture_output=True,text=True,timeout=180)
        if run.returncode:raise AssertionError('Synthetic controller export failed: '+run.stdout[-2000:]+run.stderr[-2000:])
        cls.report=cls.r.frozen.strict_json(cls.export/'study.json')
    def verify(self,report,root=None):return self.r.verifier.verify_study(report,root or self.export,allowSynthetic=True)
    def test_complete_export_verifies_and_crosses_history_boundary(self):
        self.assertFalse(self.unavailable,"Complete synthetic controller export not implemented")
        result=self.verify(self.report);self.assertTrue(result['valid']);self.assertEqual(result['completedFits'],6)
        self.assertTrue(any(len(c['reference']['history'])>129 for c in self.report['comparisons']))
        with self.assertRaises(ValueError):self.r.verifier.verify_study(self.report,self.export)
    def test_missing_duplicate_and_feature_mismatch(self):
        self.assertFalse(self.unavailable,"Complete synthetic controller export not implemented")
        import copy
        for mutation in ['missing','duplicate','feature']:
            report=copy.deepcopy(self.report)
            if mutation=='missing':report['comparisons'].pop()
            elif mutation=='duplicate':report['comparisons'][2]=report['comparisons'][0]
            else:report['comparisons'][0]['featureSHA256']='0'*64
            with self.assertRaises(ValueError):self.verify(report)
    def test_forged_witness_and_device_flag(self):
        self.assertFalse(self.unavailable,"Complete synthetic controller export not implemented")
        import copy
        for mutation in ['witness','device']:
            report=copy.deepcopy(self.report)
            if mutation=='witness':report['comparisons'][0]['outcome']['optimizationWitness']=not report['comparisons'][0]['outcome']['optimizationWitness']
            else:report['deviceAdmitted']=True
            with self.assertRaises(ValueError):self.verify(report)
    def test_rehashed_checkpoint_with_wrong_feature_binding_rejected(self):
        self.assertFalse(self.unavailable,"Complete synthetic controller export not implemented")
        import copy,shutil,json,hashlib
        root=self.folder/'tampered';shutil.copytree(self.export,root)
        report=copy.deepcopy(self.report);name='fly-baseline-epoch1.json';path=root/name;state=json.loads(path.read_text());state['featureSHA256']='0'*64;path.write_text(json.dumps(state))
        for ref in report['artifacts']:
            if ref['filename']==name:ref['sha256']=hashlib.sha256(path.read_bytes()).hexdigest()
        with self.assertRaises(ValueError):self.verify(report,root)

if __name__=='__main__':unittest.main()
