#!/usr/bin/env python3
"""One bounded training-only head diagnostic; self-test uses synthetic features."""
import argparse,datetime,hashlib,importlib.util,json,os,pathlib,platform,signal,sys,tempfile,time,uuid
ROOT=pathlib.Path(__file__).resolve().parents[2];TOOL=pathlib.Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location('frozen_v3_runner',ROOT/'tools/periodic_motion_learning/run.py')
frozen=importlib.util.module_from_spec(spec);spec.loader.exec_module(frozen);audit=frozen.audit
verify_spec=importlib.util.spec_from_file_location('head_fit_verifier',TOOL/'verify.py')
verifier=importlib.util.module_from_spec(verify_spec);verify_spec.loader.exec_module(verifier)
RECIPE='motion-head-fit-v1';GLOBAL_CLAIM=pathlib.Path('/tmp/slt-motion-head-fit-v1.lock')

def sources(folder):
    original=frozen.MOTION/'MotionReadout.swift';generated=pathlib.Path(folder)/'MotionReadout.swift'
    generated.write_text(frozen.extract_readout(original.read_text()))
    return [ROOT/'tools/motion_calibration/Compatibility.swift',*[frozen.MOTION/n for n in ['MotionDirectionTask.swift','MotionCircuit.swift','MotionLearningActivity.swift']],*[frozen.AUDIT/n for n in ['Stimulus.swift','PixelOracle.swift','Audit.swift']],*[ROOT/'tools/periodic_motion_learning'/n for n in ['Protocol.swift','Learning.swift']],generated,*sorted(TOOL.glob('*.swift'))]

def source_hashes():
    result=frozen.source_hashes()
    for path in [*sorted(TOOL.glob('*.swift')),*sorted(TOOL.glob('*.py')),ROOT/'docs/superpowers/specs/2026-11-02-motion-head-fit-design.md']:
        result[str(path.relative_to(ROOT))]=hashlib.sha256(path.read_bytes()).hexdigest()
    return result

def build(folder,deadline):
    binary=pathlib.Path(folder)/'head-fit'
    result=audit.run_bounded(['xcrun','swiftc','-swift-version','5','-O',*map(str,sources(folder)),'-o',str(binary)],audit.remaining(120,deadline))
    if result.returncode:raise RuntimeError('Compilation failed: '+result.stdout[-6000:])
    return binary

def protected_snapshot(roots=None):
    if roots is None:
        roots=[pathlib.Path('/tmp')/n for n in ['slt-periodic-motion-v3-20261102','slt-periodic-motion-v3-pilot.lock','slt-motion-benchmark-audit-20261101']]
        roots+=sorted(pathlib.Path('/tmp').glob('slt-motion-calibration-*')) or [pathlib.Path('/tmp/slt-motion-calibration-20261101')]
    roots=[pathlib.Path(p).absolute() for p in roots];entries={};missing=[]
    for root in roots:
        if not root.exists() and not root.is_symlink():missing.append(str(root));continue
        for path in [root,*sorted(root.rglob('*'))] if root.is_dir() and not root.is_symlink() else [root]:
            if path.is_symlink():entries[str(path)]=dict(kind='symlink',sha256=hashlib.sha256(os.readlink(path).encode()).hexdigest())
            elif path.is_dir():entries[str(path)]=dict(kind='directory')
            elif path.is_file():entries[str(path)]=dict(kind='file',bytes=path.stat().st_size,sha256=hashlib.sha256(path.read_bytes()).hexdigest())
            else:raise ValueError('Unsupported protected file '+str(path))
    return dict(roots=list(map(str,roots)),entries=entries,unavailable=missing)

def validate_report(report,artifacts):
    return verifier.verify_study(report,artifacts)

def finalize_report(output, report, started, deadline, clock=time.monotonic,
                    publisher=audit.publish_new,cancel_deadline=lambda:None):
    """Only a timely closing receipt accepts execution; admission is separate."""
    output=pathlib.Path(output); evidence_path=output.with_suffix('.evidence.json'); summary_path=output.with_suffix('.summary.txt')
    evidence=dict(report); evidence.pop('accepted',None)
    receipt_bytes=None; identity=None
    def guard(): audit.remaining(1,deadline,clock())
    try:
        if output.exists() or output.is_symlink(): raise FileExistsError(str(output))
        guard(); publisher(evidence_path,audit.encode(evidence),before_commit=guard)
        text=('complete='+str(report.get('complete'))+' checksPassed='+str(report.get('checksPassed'))+
              ' fits='+str(report.get('completedFits'))+'/6 deviceAdmitted='+str(report.get('deviceAdmitted',False))+'\n'+
              'Training-only diagnostic; device admission is always false. Final receipt: '+output.name+'\n')
        publisher(summary_path,text.encode(),before_commit=guard); guard()
        accepted=bool(report.get('complete') and report.get('checksPassed') and report.get('deviceAdmitted') is False)
        receipt=dict(schema=1,kind='head-fit-completion-receipt',recipe=RECIPE,complete=bool(report.get('complete')),
                     accepted=accepted,deviceAdmitted=False,
                     completedFits=report.get('completedFits'),evidenceFilename=evidence_path.name,
                     evidenceSHA256=hashlib.sha256(evidence_path.read_bytes()).hexdigest(),summaryFilename=summary_path.name,
                     summarySHA256=hashlib.sha256(summary_path.read_bytes()).hexdigest(),
                     elapsedBeforeCommitSeconds=clock()-started,overallLimitSeconds=600,reason=report.get('reason'))
        receipt_bytes=audit.encode(receipt); identity=publisher(output,receipt_bytes,before_commit=guard); guard()
        print(text,end='');print('Elapsed through closing publication:',format(clock()-started,'.6f'),'seconds;',output)
        return receipt['accepted']
    except (Exception,KeyboardInterrupt) as failure:
        cancel_deadline()
        if not evidence_path.exists() and not evidence_path.is_symlink():
            try:audit.publish_new(evidence_path,audit.encode(evidence))
            except (OSError,ValueError):pass
        if receipt_bytes is not None and output.is_file() and not output.is_symlink():
            info=output.stat(); owned=(info.st_dev,info.st_ino)==identity if identity else output.read_bytes()==receipt_bytes
            if owned:
                retained=output.with_name('.uncommitted-'+str(uuid.uuid4())+'.json')
                try:
                    os.link(output,retained)
                except OSError as archive_failure:
                    print("Provisional receipt archive unavailable: "+str(archive_failure),file=sys.stderr)
                finally:
                    # Withdrawal must not depend on archival disk space.
                    if output.is_file() and not output.is_symlink():
                        current=output.stat()
                        if (current.st_dev,current.st_ino)==(info.st_dev,info.st_ino):output.unlink()
        rejected=dict(schema=1,kind='head-fit-completion-receipt',recipe=RECIPE,accepted=False,deviceAdmitted=False,
                      complete=bool(report.get('complete')),completedFits=report.get('completedFits'),
                      elapsedBeforeCommitSeconds=max(0,clock()-started),overallLimitSeconds=600,reason=str(failure)[:2048],
                      evidenceFilename=evidence_path.name if evidence_path.is_file() else None,
                      withdrawnReceiptJSON=receipt_bytes.decode() if receipt_bytes is not None else None)
        try:audit.publish_new(output,audit.encode(rejected))
        except (OSError,ValueError):pass
        print('Finalization rejected; retained evidence: '+str(evidence_path)+'; '+str(failure),file=sys.stderr)
        return False

def main():
    parser=argparse.ArgumentParser(description=__doc__);mode=parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--self-test',action='store_true');mode.add_argument('--output',type=audit.export_path);parser.add_argument('--review',type=pathlib.Path);parser.add_argument('--fixture-output',type=pathlib.Path,help='Synthetic controller export with self-test only; never consumes a claim')
    args=parser.parse_args()
    if args.fixture_output and not args.self_test:parser.error('--fixture-output requires --self-test')
    started=time.monotonic();deadline=started+600;work_deadline=deadline-10;audit.install_stop_handlers(deadline)
    if args.self_test:
        try:
            with tempfile.TemporaryDirectory(prefix='slt-head-fit-fixtures-',dir='/tmp') as folder:
                binary=build(folder,work_deadline);tested=audit.run_bounded([str(binary),'--self-test','--graph',str(frozen.GRAPH)],audit.remaining(180,work_deadline));print(tested.stdout,end='')
                if tested.returncode:return tested.returncode
                if args.fixture_output:
                    root=args.fixture_output
                    if not root.is_absolute() or root.exists() or root.is_symlink() or not root.resolve().is_relative_to(pathlib.Path('/tmp').resolve()):raise ValueError('Synthetic root must be fresh under/tmp')
                    fixture=audit.run_bounded([str(binary),'--self-test-export','--graph',str(frozen.GRAPH),'--root',str(root)],audit.remaining(180,work_deadline));print(fixture.stdout,end='');return fixture.returncode
                return 0
        finally:signal.setitimer(signal.ITIMER_REAL,0)
    if not args.review:parser.error('--review required for the one diagnostic')
    hashes=source_hashes();review=frozen.strict_json(args.review)
    if review.get('schema')!=1 or review.get('checksPassed') is not True or not review.get('reviewer') or review.get('sourceSHA256')!=hashes:raise ValueError('Review/check receipt does not match source')
    output=args.output;output.parent.mkdir(parents=True,exist_ok=True)
    for suffix in ['.evidence.json','.summary.txt','.invocation.json','.artifacts']:
        path=output.with_suffix(suffix)
        if path.exists() or path.is_symlink():raise FileExistsError(str(path))
    details=dict(recipe=RECIPE,pid=os.getpid(),output=str(output),startedUTC=datetime.datetime.now(datetime.timezone.utc).isoformat())
    frozen.claim_once(GLOBAL_CLAIM,details);frozen.claim_once(output.with_suffix('.invocation.json'),details)
    artifacts=output.with_suffix('.artifacts');artifacts.mkdir(exist_ok=False);stage=artifacts/'study.json'
    report=None;provenance={};error=None;before=None;preserved=False
    try:
        before=protected_snapshot();audit.publish_new(artifacts/'protected-before.json',audit.encode(before))
        with tempfile.TemporaryDirectory(prefix='slt-head-fit-build-',dir='/tmp') as folder:
            binary=build(folder,work_deadline)
            revision=audit.run_bounded(['git','-C',str(ROOT),'rev-parse','HEAD'],audit.remaining(10,work_deadline))
            dirty=audit.run_bounded(['git','-C',str(ROOT),'status','--porcelain','--',*hashes],audit.remaining(10,work_deadline))
            compiler=audit.run_bounded(['xcrun','swiftc','--version'],audit.remaining(10,work_deadline))
            if revision.returncode or dirty.returncode or compiler.returncode or dirty.stdout.strip():raise ValueError('Diagnostic source must be committed and identifiable')
            if source_hashes()!=hashes:raise ValueError('Source changed during compilation')
            provenance=dict(execution='Mac CPU; sequential training-only diagnostic; no held-out panel; Swift5 -O',startedUTC=details['startedUTC'],sourceCommit=revision.stdout.strip(),sourceWorkingTreeDirty='false',compiler=compiler.stdout.strip(),os=platform.platform(),architecture=platform.machine(),binarySHA256=hashlib.sha256(binary.read_bytes()).hexdigest(),reviewSHA256=hashlib.sha256(args.review.read_bytes()).hexdigest(),extractedReadoutSHA256=hashlib.sha256(frozen.extract_readout((frozen.MOTION/'MotionReadout.swift').read_text()).encode()).hexdigest(),compilerAndPythonMemory='not sampled')
            provenance.update({'sha256:'+k:v for k,v in hashes.items()})
            metadata=pathlib.Path(folder)/'provenance.json';metadata.write_bytes(audit.encode(provenance))
            audit.publish_new(artifacts/'compiled-kernel',binary.read_bytes());audit.publish_new(artifacts/'review.json',args.review.read_bytes())
            hard=audit.remaining(470,work_deadline);soft=min(465,hard-5)
            if soft<=0:raise ValueError('Insufficient remaining diagnostic time')
            print('Starting ONE six-fit training-only diagnostic; deviceAdmitted always false.',flush=True)
            result=audit.run_bounded([str(binary),'--diagnostic','--graph',str(frozen.GRAPH),'--provenance',str(metadata),'--root',str(artifacts),'--output',str(stage),'--seconds',str(soft)],hard)
            print(result.stdout,end='')
            if not stage.is_file() or stage.stat().st_size>16*1024*1024:raise ValueError('No bounded retained study report')
            report=frozen.strict_json(stage)
            if report.get('provenance')!=provenance:raise ValueError('Study provenance differs from parent')
            if result.returncode:raise RuntimeError(report.get('reason') or 'Diagnostic runtime/protocol failure')
            validate_report(report,artifacts)
            if source_hashes()!=hashes:raise ValueError('Source changed during diagnostic')
    except (Exception,KeyboardInterrupt) as failure:
        error=str(failure) or type(failure).__name__
        if report is None and stage.is_file() and stage.stat().st_size<=16*1024*1024:
            try:report=frozen.strict_json(stage)
            except (ValueError,OSError):pass
        if report is None:report=dict(schema=1,recipe=RECIPE,seed='241',complete=False,completedFits=len(list(artifacts.glob('*-result.json'))),progressKnown=False,comparisons=[],provenance=provenance)
        report.update(checksPassed=False,deviceAdmitted=False,reason=error[:2048])
    try:
        if before is not None:
            after=protected_snapshot(before['roots']);audit.publish_new(artifacts/'protected-after.json',audit.encode(after));preserved=before==after
        if not preserved:raise ValueError('Protected evidence preservation not established')
    except (Exception,KeyboardInterrupt) as failure:
        error=str(failure);report.update(checksPassed=False,deviceAdmitted=False,reason=error[:2048])
    report['runner']=dict(elapsedBeforeFinalizationSeconds=time.monotonic()-started,overallLimitSeconds=600,compilerLimitSeconds=120,studySoftLimitSeconds=465,studyHardLimitSeconds=470,finalizationReserveSeconds=10,error=error,artifactsDirectory=artifacts.name,protectedFilesUnchanged=preserved,protectedBeforeSHA256=hashlib.sha256((artifacts/'protected-before.json').read_bytes()).hexdigest() if (artifacts/'protected-before.json').is_file() else None,protectedAfterSHA256=hashlib.sha256((artifacts/'protected-after.json').read_bytes()).hexdigest() if (artifacts/'protected-after.json').is_file() else None)
    accepted=finalize_report(output,report,started,deadline,cancel_deadline=lambda:signal.setitimer(signal.ITIMER_REAL,0));signal.setitimer(signal.ITIMER_REAL,0)
    return 0 if accepted and not error else 1
if __name__=='__main__':
    try:sys.exit(main())
    except (OSError,ValueError,RuntimeError) as failure:print(str(failure),file=sys.stderr);sys.exit(1)
