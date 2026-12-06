#!/usr/bin/env python3
"""One bounded periodic-motion V3 host pilot; --self-test never runs that study."""
import argparse
import datetime
import hashlib
import importlib.util
import json
import os
import pathlib
import platform
import signal
import sys
import tempfile
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[2]
TOOL = pathlib.Path(__file__).resolve().parent
AUDIT = ROOT / 'tools/motion_benchmark_audit'
MOTION = ROOT / 'SignLanguageTranslate/Features/Training/Experiments/Motion'
GRAPH = ROOT / 'SignLanguageTranslate/Features/Training/VisualSNN/malecns-visual-patch-v1.json'
spec = importlib.util.spec_from_file_location('frozen_audit_runner', AUDIT / 'run.py')
audit = importlib.util.module_from_spec(spec); spec.loader.exec_module(audit)
verify_spec = importlib.util.spec_from_file_location('periodic_independent_verifier', TOOL / 'verify.py')
verifier = importlib.util.module_from_spec(verify_spec); verify_spec.loader.exec_module(verifier)
RECIPE = 'periodic-motion-v3'
GLOBAL_CLAIM = pathlib.Path('/tmp/slt-periodic-motion-v3-pilot.lock')

def extract_readout(source):
    marker = '\nnonisolated struct MotionTrainingState:'
    if source.count(marker) != 1: raise ValueError('Expected unique MotionTrainingState marker')
    return source.split(marker)[0]

def sources(folder):
    original = MOTION / 'MotionReadout.swift'
    generated = pathlib.Path(folder) / 'MotionReadout.swift'
    generated.write_text(extract_readout(original.read_text()))
    return [ROOT / 'tools/motion_calibration/Compatibility.swift',
            *[MOTION / name for name in ['MotionDirectionTask.swift','MotionCircuit.swift','MotionLearningActivity.swift']],
            *[AUDIT / name for name in ['Stimulus.swift','PixelOracle.swift','Audit.swift']],
            generated, *sorted(TOOL.glob('*.swift'))]

def source_hashes():
    paths = [MOTION / n for n in ['MotionDirectionTask.swift','MotionCircuit.swift','MotionLearningActivity.swift','MotionReadout.swift']]
    paths += [AUDIT / n for n in ['Stimulus.swift','PixelOracle.swift','Audit.swift','run.py']]
    paths += [ROOT / 'tools/motion_calibration/Compatibility.swift', GRAPH, *sorted(TOOL.glob('*.swift')), *sorted(TOOL.glob('*.py'))]
    return {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}

def claim_once(path, details):
    return audit.publish_new(path,audit.encode(details))

def build(folder, deadline):
    binary = pathlib.Path(folder) / 'periodic'
    paths = sources(folder)
    result = audit.run_bounded(['xcrun','swiftc','-swift-version','5','-O',*map(str, paths),'-o',str(binary)],audit.remaining(120,deadline))
    if result.returncode: raise RuntimeError('Compilation failed: ' + result.stdout[-6000:])
    return binary,paths

def strict_json(path):
    return json.loads(pathlib.Path(path).read_text(),parse_constant=lambda s: (_ for _ in ()).throw(ValueError('Nonfinite JSON: '+s)))

def validate_report(report, artifacts=None):
    expected=[(str(s),a) for s in [181,199,227] for a in ['fly','shuffled','direct']]
    actual=[(r.get('seed'),r.get('arm')) for r in report.get('results',[])]
    if not (report.get('schema')==1 and report.get('recipe')==RECIPE and report.get('complete') is True and
            report.get('checksPassed') is True and report.get('completedJobs')==9 and actual==expected and
            report.get('featureEncodings')==73728 and report.get('productiveUpdates')==18432 and
            report.get('gates',{}).get('valid') is True and
            report.get('deviceAdmitted')==report.get('gates',{}).get('deviceAdmitted')):
        raise ValueError('Incomplete/invalid study counts, identity or gate matrix')
    for result in report['results']:
        if result.get('completedEpochs')!=8 or result.get('updates')!=2048 or len(result.get('history',[]))!=8:
            raise ValueError('Invalid productive progress')
    references=report.get('artifacts',[])
    if len(references)!=84 or len({x.get('filename') for x in references})!=84:
        raise ValueError('Expected three manifests,72 epoch states,nine results')
    if artifacts is not None:
        root=pathlib.Path(artifacts)
        for ref in references:
            name=ref['filename']
            if pathlib.Path(name).name!=name: raise ValueError('Artifact escapes study root')
            path=root/name
            if path.is_symlink() or not path.is_file() or path.stat().st_size>16*1024*1024:
                raise ValueError('Missing/unsafe/oversized study artifact')
            if hashlib.sha256(path.read_bytes()).hexdigest()!=ref['sha256']: raise ValueError('Artifact SHA mismatch')
        verifier.verify_study(report,root)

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
              ' jobs='+str(report.get('completedJobs'))+'/9 deviceAdmitted='+str(report.get('deviceAdmitted',False))+'\n'+
              'Execution acceptance and scientific admission are separate. Final receipt: '+output.name+'\n')
        publisher(summary_path,text.encode(),before_commit=guard); guard()
        accepted=bool(report.get('complete') and report.get('checksPassed'))
        receipt=dict(schema=1,kind='periodic-motion-completion-receipt',recipe=RECIPE,complete=bool(report.get('complete')),
                     accepted=accepted,deviceAdmitted=accepted and bool(report.get('deviceAdmitted')),
                     completedJobs=report.get('completedJobs'),evidenceFilename=evidence_path.name,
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
        rejected=dict(schema=1,kind='periodic-motion-completion-receipt',recipe=RECIPE,accepted=False,deviceAdmitted=False,
                      complete=bool(report.get('complete')),completedJobs=report.get('completedJobs'),
                      elapsedBeforeCommitSeconds=max(0,clock()-started),overallLimitSeconds=600,reason=str(failure)[:2048],
                      evidenceFilename=evidence_path.name if evidence_path.is_file() else None,
                      withdrawnReceiptJSON=receipt_bytes.decode() if receipt_bytes is not None else None)
        try:audit.publish_new(output,audit.encode(rejected))
        except (OSError,ValueError):pass
        print('Finalization rejected; retained evidence: '+str(evidence_path)+'; '+str(failure),file=sys.stderr)
        return False

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    mode=parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--self-test',action='store_true');mode.add_argument('--output',type=audit.export_path)
    parser.add_argument('--review',type=pathlib.Path,help='Source-hash review/check receipt, required for scientific pilot')
    args=parser.parse_args()
    started=time.monotonic(); deadline=started+600; work_deadline=deadline-10
    audit.install_stop_handlers(deadline)
    if args.self_test:
        try:
            with tempfile.TemporaryDirectory(prefix='slt-periodic-fixtures-',dir='/tmp') as folder:
                binary,_=build(folder,work_deadline)
                result=audit.run_bounded([str(binary),'--self-test'],audit.remaining(180,work_deadline))
                print(result.stdout,end='');return result.returncode
        finally:signal.setitimer(signal.ITIMER_REAL,0)
    if not args.review:parser.error('--review is required before the one scientific pilot')
    hashes=source_hashes();review=strict_json(args.review)
    if review.get('schema')!=1 or review.get('checksPassed') is not True or not review.get('reviewer') or review.get('sourceSHA256')!=hashes:
        raise ValueError('Review/check receipt does not match current source')
    output=args.output;output.parent.mkdir(parents=True,exist_ok=True)
    for suffix in ['.evidence.json','.summary.txt','.invocation.json','.artifacts']:
        path=output.with_suffix(suffix)
        if path.exists() or path.is_symlink():raise FileExistsError(str(path))
    details=dict(pid=os.getpid(),recipe=RECIPE,output=str(output),startedUTC=datetime.datetime.now(datetime.timezone.utc).isoformat())
    claim_once(GLOBAL_CLAIM,details) # Intentionally retained; no implicit second trial.
    claim_once(output.with_suffix('.invocation.json'),details)
    artifacts=output.with_suffix('.artifacts');artifacts.mkdir(exist_ok=False)
    stage=artifacts/'study.json';provenance={};report=None;error=None
    try:
        with tempfile.TemporaryDirectory(prefix='slt-periodic-build-',dir='/tmp') as folder:
            binary,paths=build(folder,work_deadline)
            revision=audit.run_bounded(['git','-C',str(ROOT),'rev-parse','HEAD'],audit.remaining(10,work_deadline))
            dirty=audit.run_bounded(['git','-C',str(ROOT),'status','--porcelain','--',*hashes.keys()],audit.remaining(10,work_deadline))
            compiler=audit.run_bounded(['xcrun','swiftc','--version'],audit.remaining(10,work_deadline))
            if revision.returncode or dirty.returncode or compiler.returncode or dirty.stdout.strip():raise ValueError('Pilot source must be committed and identifiable')
            if source_hashes()!=hashes:raise ValueError('Source changed during compilation')
            provenance=dict(execution='Mac CPU; one sequential process; Swift5 -O; fixed9-job pilot',
                            startedUTC=details['startedUTC'],sourceCommit=revision.stdout.strip(),sourceWorkingTreeDirty='false',
                            compiler=compiler.stdout.strip(),os=platform.platform(),architecture=platform.machine(),
                            binarySHA256=hashlib.sha256(binary.read_bytes()).hexdigest(),reviewSHA256=hashlib.sha256(args.review.read_bytes()).hexdigest(),
                            extractedReadoutSHA256=hashlib.sha256(extract_readout((MOTION/'MotionReadout.swift').read_text()).encode()).hexdigest())
            provenance.update({'sha256:'+k:v for k,v in hashes.items()})
            metadata=pathlib.Path(folder)/'provenance.json';metadata.write_bytes(audit.encode(provenance))
            audit.publish_new(artifacts/'compiled-kernel',binary.read_bytes())
            audit.publish_new(artifacts/'review.json',args.review.read_bytes())
            hard=audit.remaining(470,work_deadline);soft=min(465,hard-5)
            if soft<=0:raise ValueError('Insufficient time remaining for pilot')
            print('Starting the ONE fixed9-job periodic pilot; no device operation.',flush=True)
            result=audit.run_bounded([str(binary),'--study','--provenance',str(metadata),'--seconds',str(soft),
                                      '--output',str(stage),'--root',str(artifacts),'--graph',str(GRAPH)],hard)
            print(result.stdout,end='')
            if not stage.is_file() or stage.stat().st_size>16*1024*1024:raise ValueError('Study did not retain a bounded report')
            report=strict_json(stage)
            if result.returncode:raise RuntimeError(report.get('reason') or 'Study runtime/protocol failure')
            validate_report(report,artifacts)
            if source_hashes()!=hashes:raise ValueError('Source changed during pilot')
    except (Exception,KeyboardInterrupt) as failure:
        error=str(failure) or type(failure).__name__
        if report is None and stage.is_file() and stage.stat().st_size<=16*1024*1024:
            try:report=strict_json(stage)
            except (ValueError,OSError):pass
        if report is None:report=dict(schema=1,recipe=RECIPE,complete=False,completedJobs=None,progressKnown=False,results=[],provenance=provenance)
        report.update(checksPassed=False,deviceAdmitted=False,reason=error[:2048])
    report['runner']=dict(elapsedBeforeFinalizationSeconds=time.monotonic()-started,overallLimitSeconds=600,
                         finalizationReserveSeconds=10,compilerLimitSeconds=120,studySoftLimitSeconds=465,
                         studyHardLimitSeconds=470,error=error,artifactsDirectory=artifacts.name)
    accepted=finalize_report(output,report,started,deadline,cancel_deadline=lambda:signal.setitimer(signal.ITIMER_REAL,0))
    signal.setitimer(signal.ITIMER_REAL,0)
    return 0 if accepted and not error else 1

if __name__=='__main__':
    try:sys.exit(main())
    except (OSError,ValueError,RuntimeError) as failure:
        print(str(failure),file=sys.stderr);sys.exit(1)
