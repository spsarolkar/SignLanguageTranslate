#!/usr/bin/env python3
"""Bounded, training-free Mac pixel audit. --self-test never runs full panels."""
import argparse
import datetime
import hashlib
import json
import math
import os
import pathlib
import platform
import signal
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[2]
TOOL = pathlib.Path(__file__).resolve().parent
MOTION = ROOT / 'SignLanguageTranslate/Features/Training/Experiments/Motion/MotionDirectionTask.swift'

def export_path(value):
    path = pathlib.Path(value)
    if not path.is_absolute() or path.suffix != '.json' or path.exists() or path.is_symlink():
        raise ValueError('Report must be a fresh absolute .json path under /tmp')
    canonical = path.resolve()
    if not canonical.is_relative_to(pathlib.Path('/tmp').resolve()):
        raise ValueError('Reports must remain under /tmp')
    return canonical

# selectors treats InterruptedError as a retryable system-call interruption.
class RunnerInterrupted(RuntimeError):
    pass

def install_stop_handlers(deadline=None):
    def interrupted(number, _frame):
        raise RunnerInterrupted('Overall time budget exhausted' if number == signal.SIGALRM else 'Runner interrupted by signal ' + str(number))
    for number in [signal.SIGINT, signal.SIGTERM]: signal.signal(number, interrupted)
    if deadline is not None:
        signal.signal(signal.SIGALRM, interrupted)
        signal.setitimer(signal.ITIMER_REAL, max(0.001, deadline-time.monotonic()))

def publish_new(path, data, before_commit=None):
    """Atomic no-overwrite publication; budget check follows the expensive fsync."""
    path = pathlib.Path(path); path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.audit-publish-', dir=str(path.parent))
    linked = False; identity = None
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data); stream.flush(); os.fsync(stream.fileno())
        if before_commit: before_commit()
        mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGALRM})
        try:
            os.link(temporary, str(path)); linked = True
            info = os.stat(temporary); identity = (info.st_dev,info.st_ino)
        finally: signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        return identity
    except BaseException:
        if linked and path.exists() and not path.is_symlink():
            info=path.stat()
            if (info.st_dev,info.st_ino)==identity: path.unlink()
        raise
    finally: os.unlink(temporary)

def remaining(cap, deadline, now=None):
    now = time.monotonic() if now is None else now
    if not all(math.isfinite(x) for x in [cap, deadline, now]) or cap <= 0 or deadline <= now:
        raise ValueError('Overall time budget exhausted or invalid')
    return min(cap, deadline - now)

def run_bounded(command, timeout):
    process = None
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM, signal.SIGALRM})
    try:
        process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, start_new_session=True)
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
        output, _ = process.communicate(timeout=timeout)
        return subprocess.CompletedProcess(command, process.returncode, output)
    except BaseException:
        if process is not None:
            try: os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError: pass
            process.communicate()
        raise
    finally: signal.pthread_sigmask(signal.SIG_SETMASK, mask)

def failure_report(reason, provenance, elapsed, started=False):
    return dict(schema=1, recipe='motion-benchmark-audit-v1', plannedClips=3840,
                complete=False, accepted=False, completedClips=None if started else 0,
                progressKnown=not started, panels=[], reason=str(reason)[:1024],
                elapsedSeconds=elapsed if math.isfinite(elapsed) and elapsed >= 0 else 0,
                provenance=provenance)

def encode(value):
    return (json.dumps(value, sort_keys=True, indent=2, allow_nan=False) + '\n').encode()

def finalize_report(output, report, started, deadline, clock=time.monotonic,
                    publisher=publish_new, stage=None, cancel_deadline=lambda:None):
    """Evidence/summary first; only the closing receipt can accept the audit."""
    output = pathlib.Path(output); evidence_path=output.with_suffix('.evidence.json'); summary_path=output.with_suffix('.summary.txt')
    evidence=dict(report); checks=evidence.pop('accepted',False); evidence['checksPassed']=checks
    receipt_bytes=None; identity=None
    def guard_time(): remaining(1,deadline,clock())
    try:
        if output.exists() or output.is_symlink(): raise FileExistsError(str(output))
        guard_time(); publisher(evidence_path,encode(evidence),before_commit=guard_time)
        text=('complete='+str(report.get('complete'))+' checksPassed='+str(checks)+' clips='+str(report.get('completedClips'))+'/3840\n'
              'Static fixed-frame25% is structural, not neural accuracy. Final acceptance is in '+output.name+'.\n')
        publisher(summary_path,text.encode(),before_commit=guard_time)
        if stage and pathlib.Path(stage).exists(): pathlib.Path(stage).unlink()
        guard_time()
        receipt=dict(schema=1,kind='audit-completion-receipt',recipe='motion-benchmark-audit-v1',
                     complete=bool(report.get('complete')),accepted=bool(report.get('complete') and checks),
                     completedClips=report.get('completedClips'),evidenceFilename=evidence_path.name,
                     evidenceSHA256=hashlib.sha256(evidence_path.read_bytes()).hexdigest(),
                     summaryFilename=summary_path.name,summarySHA256=hashlib.sha256(summary_path.read_bytes()).hexdigest(),
                     elapsedBeforeCommitSeconds=clock()-started,overallLimitSeconds=300,reason=report.get('reason'))
        receipt_bytes=encode(receipt)
        identity=publisher(output,receipt_bytes,before_commit=guard_time)
        guard_time() # A slow final commit also cannot leave a passing receipt.
        elapsed=clock()-started
        remaining(1,deadline,elapsed+started)
        print(text,end='');print('Total elapsed through final publication:',format(elapsed,'.6f'),'seconds; report:',output)
        return receipt['accepted']
    except (Exception,KeyboardInterrupt) as failure:
        cancel_deadline()
        if not evidence_path.exists() and not evidence_path.is_symlink():
            try: publish_new(evidence_path,encode(evidence))
            except (OSError,ValueError): pass
        # Withdraw only this invocation's provisional receipt, preserving its bytes.
        if receipt_bytes is not None and output.is_file() and not output.is_symlink():
            info=output.stat()
            owned=(info.st_dev,info.st_ino)==identity if identity else output.read_bytes()==receipt_bytes
            if owned:
                retained=output.with_name('.uncommitted-'+str(uuid.uuid4())+'.json')
                os.link(output,retained); output.unlink()
        rejected=dict(schema=1,kind='audit-completion-receipt',recipe='motion-benchmark-audit-v1',accepted=False,
                      complete=bool(report.get('complete')),completedClips=report.get('completedClips'),
                      elapsedBeforeCommitSeconds=max(0,clock()-started),overallLimitSeconds=300,
                      reason=str(failure)[:1024],evidenceFilename=evidence_path.name if evidence_path.is_file() else None)
        try: publish_new(output,encode(rejected))
        except (OSError,ValueError): pass # Existing data is never replaced.
        retained=str(evidence_path) if evidence_path.is_file() else (str(stage) if stage and pathlib.Path(stage).is_file() else 'none available')
        print('Audit finalization failed; retained evidence: '+retained+'; '+str(failure),file=sys.stderr)
        return False

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--self-test', action='store_true')
    mode.add_argument('--output', type=export_path)
    args = parser.parse_args()
    if sys.platform != 'darwin': parser.error('This tool uses the existing Mac Swift compiler')
    started = time.monotonic(); deadline = started + 300
    install_stop_handlers(deadline)
    work_deadline=deadline-10 # Explicit finalization reserve, never spent on children.
    sources = [MOTION, *sorted(TOOL.glob('*.swift'))]
    output = args.output
    stage = None; provenance = {}; report = None; error = None; audit_started = False
    if output:
        output.parent.mkdir(parents=True, exist_ok=True)
        summary = output.with_suffix('.summary.txt')
        if summary.exists() or summary.is_symlink(): raise ValueError('Summary already exists; refusing audit')
        # A retained invocation receipt prevents concurrent duplicate starts at this destination.
        claim = output.with_suffix('.invocation.json')
        publish_new(claim, encode({'pid': os.getpid(), 'startedUTC': datetime.datetime.now(datetime.timezone.utc).isoformat()}))
        stage = output.parent / ('.audit-staged-' + str(uuid.uuid4()) + '.json')
    try:
        with tempfile.TemporaryDirectory(prefix='slt-motion-audit-build-', dir='/tmp') as folder:
            binary = pathlib.Path(folder) / 'audit'
            built = run_bounded(['xcrun', 'swiftc', '-swift-version', '5', '-O', *map(str, sources), '-o', str(binary)], remaining(120, work_deadline))
            if built.returncode: raise RuntimeError('Compilation failed: ' + built.stdout[-4000:])
            if args.self_test:
                tested = run_bounded([str(binary), '--self-test'], remaining(180, work_deadline))
                print(tested.stdout, end=''); return tested.returncode
            compiler = run_bounded(['xcrun', 'swiftc', '--version'], remaining(10, work_deadline))
            if compiler.returncode: raise RuntimeError('Compiler identity unavailable')
            revision = run_bounded(['git', '-C', str(ROOT), 'rev-parse', 'HEAD'], remaining(10, work_deadline))
            if revision.returncode: raise RuntimeError('Source identity unavailable')
            dirty = run_bounded(['git', '-C', str(ROOT), 'status', '--porcelain', '--', *map(str, [*sources, TOOL / 'run.py'])], remaining(10, work_deadline))
            if dirty.returncode: raise RuntimeError('Source state unavailable')
            provenance = dict(execution='Mac CPU; one streaming process; Swift5 -O; no neural/device operation',
                              startedUTC=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                              compiler=compiler.stdout.strip(), os=platform.platform(), architecture=platform.machine(),
                              sourceCommit=revision.stdout.strip(), sourceWorkingTreeDirty=str(bool(dirty.stdout.strip())).lower(),
                              binarySHA256=hashlib.sha256(binary.read_bytes()).hexdigest())
            for path in [*sources, pathlib.Path(__file__).resolve()]:
                provenance['sha256:' + str(path.relative_to(ROOT))] = hashlib.sha256(path.read_bytes()).hexdigest()
            metadata = pathlib.Path(folder) / 'provenance.json'; metadata.write_bytes(encode(provenance))
            hard = remaining(180, work_deadline)
            soft = min(175, hard - 5)
            if soft <= 0: raise ValueError('Insufficient remaining time for audit and export')
            print('Starting the single fixed 3,840-clip audit; no neural model or device operation.', flush=True)
            audit_started = True
            result = run_bounded([str(binary), '--audit', '--provenance', str(metadata), '--seconds', str(soft), '--output', str(stage)], hard)
            if not stage.is_file() or stage.stat().st_size > 16 * 1024 * 1024:
                raise RuntimeError('Audit did not retain a bounded report: ' + result.stdout[-1024:])
            report = json.loads(stage.read_text())
            if result.returncode and report.get('accepted'): raise RuntimeError('Inconsistent audit exit/result')
            if result.returncode: error = report.get('reason', 'Audit exited without acceptance')
    except (Exception, KeyboardInterrupt) as failure:
        error = str(failure) or type(failure).__name__
        if stage and stage.is_file():
            try: report = json.loads(stage.read_text())
            except (ValueError, OSError): pass
        if report is None: report = failure_report(error, provenance, time.monotonic() - started, audit_started)
        report['accepted'] = False; report['reason'] = error[:1024]
    if args.self_test:
        print(error or 'Self-test failed', file=sys.stderr); return 1
    report['runner'] = dict(elapsedBeforeFinalizationSeconds=time.monotonic()-started,overallLimitSeconds=300,
                            finalizationReserveSeconds=10,compilerLimitSeconds=120,auditSoftLimitSeconds=175,
                            auditHardLimitSeconds=180,error=error)
    accepted=finalize_report(output,report,started,deadline,stage=stage,
                             cancel_deadline=lambda:signal.setitimer(signal.ITIMER_REAL,0))
    signal.setitimer(signal.ITIMER_REAL,0)
    return 0 if accepted and not error else 1

if __name__ == '__main__':
    try: sys.exit(main())
    except (OSError, ValueError) as failure:
        print(str(failure), file=sys.stderr); sys.exit(1)
