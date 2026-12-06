import importlib.util
import pathlib
import unittest

HERE = pathlib.Path(__file__).resolve().parent

def runner():
    path = HERE / 'run.py'
    if not path.exists(): return None
    spec = importlib.util.spec_from_file_location('periodic_runner', path)
    module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
    return module

class SourceAdapterTests(unittest.TestCase):
    def test_exact_readout_extraction_and_ambiguous_marker_rejection(self):
        r = runner()
        self.assertIsNotNone(r, 'Host adapter is not implemented')
        prefix = 'import Foundation\nstruct A {}\n'
        marker = '\nnonisolated struct MotionTrainingState:'
        self.assertEqual(r.extract_readout(prefix + marker + ' Codable {}'), prefix)
        for source in [prefix, prefix + marker + marker]:
            with self.assertRaises(ValueError): r.extract_readout(source)


class RunnerBoundaryTests(unittest.TestCase):
    def test_publication_failure_never_leaves_accepted_receipt(self):
        import tempfile, json, time
        r = runner()
        self.assertTrue(callable(getattr(r,'finalize_report',None)), 'V3 closing receipt is not implemented')
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output = pathlib.Path(folder)/'result.json'
            def failing(path,data,before_commit=None):
                if str(path).endswith('.summary.txt'): raise OSError('fixture export failure')
                return r.audit.publish_new(path,data,before_commit)
            now = time.monotonic()
            self.assertFalse(r.finalize_report(output,dict(complete=True,checksPassed=True,deviceAdmitted=True),now,now+10,publisher=failing))
            self.assertFalse(json.loads(output.read_text())['accepted'])
            evidence=json.loads(output.with_suffix('.evidence.json').read_text())
            self.assertNotIn('accepted',evidence)

    def test_late_final_commit_is_withdrawn_but_preserved(self):
        import tempfile, json
        r=runner(); self.assertTrue(callable(getattr(r,'finalize_report',None)))
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output=pathlib.Path(folder)/'result.json'; now=[0.0]
            def slow(path,data,before_commit=None):
                identity=r.audit.publish_new(path,data,before_commit)
                if pathlib.Path(path)==output: now[0]=11
                return identity
            self.assertFalse(r.finalize_report(output,dict(complete=True,checksPassed=True,deviceAdmitted=True),0,10,clock=lambda:now[0],publisher=slow))
            self.assertFalse(json.loads(output.read_text())['accepted'])
            self.assertEqual(len(list(output.parent.glob('.uncommitted-*.json'))),1)

    def test_archival_failure_still_withdraws_owned_acceptance(self):
        import tempfile,json,errno
        from unittest import mock
        r=runner()
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            output=pathlib.Path(folder)/'result.json'; now=[0.0]; original_link=r.os.link
            def link(source,destination,*args,**kwargs):
                if pathlib.Path(destination).name.startswith('.uncommitted-'): raise OSError(errno.ENOSPC,'fixture archive full')
                return original_link(source,destination,*args,**kwargs)
            def slow(path,data,before_commit=None):
                identity=r.audit.publish_new(path,data,before_commit)
                if pathlib.Path(path)==output:now[0]=11
                return identity
            with mock.patch.object(r.os,'link',side_effect=link):
                try:accepted=r.finalize_report(output,dict(complete=True,checksPassed=True,deviceAdmitted=True),0,10,clock=lambda:now[0],publisher=slow)
                except OSError as failure:self.fail('Archival failure escaped before withdrawal: '+str(failure))
            self.assertFalse(accepted)
            self.assertFalse(json.loads(output.read_text())['accepted'])
            self.assertTrue(output.with_suffix('.evidence.json').is_file())
            self.assertTrue(json.loads(json.loads(output.read_text())['withdrawnReceiptJSON'])['accepted'])

    def test_global_invocation_claim_has_no_automatic_retry(self):
        import tempfile
        r=runner(); self.assertTrue(callable(getattr(r,'claim_once',None)))
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            lock=pathlib.Path(folder)/'pilot.lock'
            r.claim_once(lock,{'fixture':True})
            with self.assertRaises(FileExistsError): r.claim_once(lock,{'fixture':False})
            self.assertIn('true',lock.read_text())

    def test_incomplete_or_false_child_report_cannot_pass(self):
        r=runner(); self.assertTrue(callable(getattr(r,'validate_report',None)))
        for value in [{},dict(recipe='periodic-motion-v3',complete=True,checksPassed=True,results=[])]:
            with self.assertRaises(ValueError):r.validate_report(value)

    def test_process_timeout_reaps_its_process_group(self):
        import tempfile, subprocess, time, os, signal
        r=runner()
        with tempfile.TemporaryDirectory(dir='/tmp') as folder:
            childpid=pathlib.Path(folder)/'pid'
            code='import subprocess,time,pathlib; p=subprocess.Popen(["/bin/sleep","30"]); pathlib.Path('+repr(str(childpid))+').write_text(str(p.pid)); time.sleep(30)'
            with self.assertRaises(subprocess.TimeoutExpired):r.audit.run_bounded(['/usr/bin/python3','-c',code],0.5)
            pid=int(childpid.read_text());time.sleep(0.05)
            result=subprocess.run(['ps','-p',str(pid),'-o','stat='],capture_output=True,text=True)
            self.assertTrue(result.returncode!=0 or result.stdout.strip().startswith('Z'),'Child still running')

class IndependentVerifierTests(unittest.TestCase):
    def test_independent_seed_order_and_original_head_goldens(self):
        path=HERE/'verify.py'
        self.assertTrue(path.exists(),'Independent verifier absent')
        spec=importlib.util.spec_from_file_location('periodic_verifier',path)
        v=importlib.util.module_from_spec(spec);spec.loader.exec_module(v)
        self.assertEqual(v.order_hash(181,1),'a297a9db57ed7199475c9ac26779109c81fd9e9e788664e3753cf1710166e935')
        self.assertEqual(v.double_hash(v.original_weights(181,100)),'31c4e655e6259eb2fc63aaed63c8a4dd1e8ffc0a7736ed6d07e9398c5888c40f')
        self.assertEqual(v.permutation(181,'id'),[0,1,5,8,3,9,14,10,13,11,7,2,15,12,16,6,4,17])
        with self.assertRaises(ValueError):v.verify_study({},HERE)

def verifier_fixture(root,v):
    """Synthetic hashes/score matrix only; no raster,features or neural run."""
    import json,hashlib,collections
    def digest(text):return hashlib.sha256(text.encode()).hexdigest()
    def write(name,value,kind=None):
        data=(json.dumps(value,sort_keys=True,separators=(',',':'))+'\n').encode();(root/name).write_bytes(data)
        if kind:refs.append(dict(filename=name,sha256=v.sha(data),kind=kind))
        return v.sha(data)
    def score(correct,ce):
        c=[0]*16
        for label,n in enumerate(correct):c[label*5]=n;c[label*4+(label+1)%4]=64-n
        return dict(confusion=c,meanCE=ce,total=256,correct=sum(correct),perClassCorrect=correct,recalls=[n/64 for n in correct])
    refs=[];ids={}
    for seed in v.SEEDS:
        parts=[]
        panels=['reference','reference','reference','phase-only','speed-only','contrast-only','speed-and-contrast']
        for split,panel in zip(v.SPLITS,panels):
            actual=seed if split=='train' else seed^(0xa5a5a5a5a5a5a5a5 if split=='validation' else 0x5a5a5a5a5a5a5a5a)
            rng=actual^0x243f6a8885a308d3;draws=[]
            for _ in range(4):rng,draw=v.next_rng(rng);draws.append((draw>>11)/9007199254740992)
            x,y,high,low=draws;high=.7+.2*high;low=.45+.15*low
            if split=='phase':x=(x+.5)%1;y=(y+.5)%1
            clips=[]
            for q in range(64):
                for label in range(4):
                    normal=lambda lab:digest(f'{seed}/{split}/{q}/{lab}')
                    controls={'normal':normal(label)}
                    if split in v.TESTS:controls.update(reversed=normal(label^1),first=digest(f'{seed}/{split}/{q}/first'),final=digest(f'{seed}/{split}/{q}/final'),sorted=digest(f'{seed}/{split}/{q}/{label//2}/sorted'),permuted=digest(f'{seed}/{split}/{q}/{label}/permuted'))
                    frames=[digest(f'{seed}/{split}/frame/{(q+t*(1 if label%2==0 else -1))%64}') for t in range(18)]
                    clips.append(dict(sourceID=f'motion-benchmark-audit-v1/{actual}/{panel}/{q%8}-{q//8}/{label}',label=label,frameSHA256=frames,controlSHA256=controls))
            digests=[]
            for t in range(18):digests.append([digest('\n'.join(sorted(c['frameSHA256'][t] for c in clips if c['label']==label))+'\n') for label in range(4)])
            balance=dict(balanced=True,counts=[[64]*4]*18,uniqueCounts=[[64]*4]*18,digests=digests)
            parts.append(dict(partition=split,actualRasterSeed=str(actual),rasterPanel=panel,deltaX=x,deltaY=y,contrast=low if split in ['contrast','speed-and-contrast'] else high,speed=2 if split in ['speed','speed-and-contrast'] else 1,permutation=v.permutation(seed,split),clips=clips,frameBalance=balance))
        ids[seed]=write(f'{seed}-inputs.json',dict(recipe='periodic-motion-v3',nominalSeed=str(seed),partitions=parts),'input-manifest')
    graph=v.load(v.ROOT/'SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json')
    results=[]
    for seed in v.SEEDS:
        for arm in ['fly','shuffled','direct']:
            width=111 if arm=='direct' else 100;initial=dict(width=width,weights=v.original_weights(seed,width));history=[]
            a=score([24]*4,1.4);b=score([48]*4,.7)
            baseline=dict(confusion=[64 if i%4==0 else 0 for i in range(16)],meanCE=1.4,total=256,correct=64,perClassCorrect=[64,0,0,0],recalls=[1,0,0,0])
            reverse=dict(b);reverse['confusion']=[b['confusion'][(row^1)*4+col] for row in range(4) for col in range(4)];reverse['meanCE']=2;reverse['perClassCorrect']=[reverse['confusion'][i*5] for i in range(4)];reverse['correct']=sum(reverse['perClassCorrect']);reverse['recalls']=[n/64 for n in reverse['perClassCorrect']]
            panels={s:dict(initial=a,final=b,controls=dict(first=baseline,final=baseline,zero=baseline,sorted=score([32]*4,1.2),permuted=b,reversed=reverse,reversedOpposite=b)) for s in v.TESTS}
            for epoch in range(1,9):
                weights=list(initial['weights'])
                for i in range(4):weights[i*(width+1)+i]+=.1*epoch
                head=dict(width=width,weights=weights)
                history.append(dict(epoch=epoch,onlineTrainCE=1,validation=b,orderSHA256=v.order_hash(seed,epoch),headSHA256=v.double_hash(weights)))
                write(f'{seed}-{arm}-epoch{epoch}.json',dict(recipe='periodic-motion-v3',seed=str(seed),arm=arm,inputIdentity=ids[seed],completedEpoch=epoch,updates=epoch*256,head=head,history=list(history)),'epoch-checkpoint')
            wiring='direct-no-recurrence' if arm=='direct' else v.sha(json.dumps(graph['connectome' if arm=='fly' else 'shuffled'],separators=(',',':')).encode())
            r=dict(recipe='periodic-motion-v3',seed=str(seed),arm=arm,inputIdentity=ids[seed],graphSHA256=v.GRAPH_SHA,wiringSHA256=wiring,configuredGain=.9,effectiveRecurrenceGain=0 if arm=='direct' else .9,originalHead=initial,finalHead=head,completedEpochs=8,updates=2048,history=history,trainInitial=a,trainFinal=b,panels=panels,activity=dict(clips=256,nonzeroClips=244,rawMeanVariance=2e-8,noninputSpikeFraction=.25,clippedVoltages=0),featureHashes={key:digest(key) for key in ['train/normal','validation/normal']+[s+'/'+c for s in v.TESTS for c in v.CONTROLS]})
            write(f'{seed}-{arm}-result.json',r,'result');results.append(r)
    gates=dict(valid=True,deviceAdmitted=True,reasons=[],flyPanels={str(s):{p:[] for p in v.TESTS} for s in v.SEEDS})
    return dict(schema=1,recipe='periodic-motion-v3',complete=True,checksPassed=True,deviceAdmitted=True,completedJobs=9,featureEncodings=73728,productiveUpdates=18432,peakResidentBytes=1024,elapsedSeconds=1,results=results,artifacts=refs,gates=gates)

class FullVerifierFixtureTests(unittest.TestCase):
    def setUp(self):
        import tempfile
        self.temp=tempfile.TemporaryDirectory(dir='/tmp');self.addCleanup(self.temp.cleanup);self.root=pathlib.Path(self.temp.name)
        self.v=runner().verifier;self.report=verifier_fixture(self.root,self.v)
    def test_complete_synthetic_matrix_and_checkpoint_tampering(self):
        self.assertTrue(self.v.verify_study(self.report,self.root)['deviceAdmitted'])
        path=self.root/'181-fly-epoch3.json';path.write_text('{}')
        with self.assertRaises(ValueError):self.v.verify_study(self.report,self.root)
    def test_actual_seed_nuisance_is_reconstructed_not_just_range_checked(self):
        import json
        path=self.root/'181-inputs.json';data=self.v.load(path);data['partitions'][0]['deltaX']=.123
        path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):self.v.manifest(path,181)

if __name__ == '__main__': unittest.main()
