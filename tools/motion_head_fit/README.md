# Training-only motion head diagnostic

Approved [design](../../docs/superpowers/specs/2026-11-02-motion-head-fit-design.md) and [plan](../../docs/superpowers/plans/2026-11-02-motion-head-fit.md). This tool never builds, deploys, queries or starts an iPad app.

From the repo root:

```
/usr/bin/python3 -B tools/motion_head_fit/run.py --self-test
/usr/bin/python3 -B -m unittest discover -s tools/motion_head_fit -p 'test_*.py'
```

Self-tests use synthetic features and the frozen seed131 raster/kernel parity fixture. They do not encode the real seed241 panel. The real diagnostic requires committed source, completed checks and a matching source-review receipt:

```
/usr/bin/python3 -B tools/motion_head_fit/run.py --output /tmp/<fresh-directory>/report.json --review <review.json>
```

The review JSON has schema1,reviewer identity,checksPassed=true and the exact sourceSHA256 map from source_hashes(). All compiled dependencies, full readout source/extracted prefix and protected graph identities are retained. Existing V3/audit/calibration/product sources remain unchanged. A separate retained `/tmp/slt-motion-head-fit-v1.lock` prevents accidental reruns; do not remove it to repeat a failed/capped diagnostic.

One fresh development training seed241,256clips,fly/shuffled/direct,768 feature encodings. Each arm saves canonical Float64LE features and labels, then fits the unchanged eight-epoch production SGD baseline and an affine full-batch reference. Both heads start identically. The reference uses step1, Frobenius radius8 including biases, at most8192steps and numerical convex gap<=1e-4. An iteration cap is an inconclusive bounded fit, rather than a runtime failure. No validation/test panels, classifier selection or parameter search are constructed.

The numeric core has independent finite-difference/analytic-optimum/identical-feature fixtures. Saved feature groups provide an exact collision-based training accuracy ceiling; near-equal vectors never establish that bound. A small convex gap concerns cross-entropy within the radius8 head class, not maximum accuracy, all classifiers or held-out recognition. Training-fit witness means>=244/256 and>=60/64 in every class; it is not a device gate. `deviceAdmitted` is always false.

Total600s,compiler<=120s,studysoft<=465s/hard<=470s cappedremaining,finalization reserve10s,sampled study RSS<=512MiB. Compiler/Python memory is explicitly not sampled. One sequential CPU process, no automatic retry/recovery. Every baseline epoch retains full state; reference state and hash-bound history segments retain step0,every128steps and final termination. Final results contain every scalar step. Partial files remain after interruption.

Available prior V3/audit/calibration raw files and the V3 lock are inventoried by content before/after. Unavailable historical artifacts are reported as unavailable. The immutable evidence/summary precede the closing receipt. Failed/late finalization cannot leave this invocation's provisional acceptance, even if archival space fails. Only the closing receipt can accept valid completed execution; fit quality is separate.

The independent Python verifier reads saved training features, checks labels/shape/normalization/identities, recomputes head scores/gradients/gaps at retained full states, checks all scalar history/segments/counters/outcomes and protected-file inventories. This is arithmetic verification on training data; it performs no new circuit execution, parameter fitting or held-out scoring:

```
/usr/bin/python3 -B tools/motion_head_fit/verify.py --receipt /tmp/<directory>/report.json
```

Raw artifacts are under/tmp and may later be cleared. Measured summaries/hashes are retained in docs/experiments/motion-queue.md. Any revised decoder, held-out confirmation, deployment or graph/sign expansion needs a subsequent fixed design.

The end-to-end fixture uses `--self-test --fixture-output /tmp/<fresh-root>` to export six fits through the real controller, using explicitly synthetic near-collinear features and source IDs. It creates no seed241 raster/circuit observation and consumes no scientific claim. Histories cross128-step checkpoints. Only explicit `allowSynthetic=True` test verification accepts these artifacts; production/receipt validation rejects the fixture flag. Mutation tests cover missing/duplicate fits, wrong feature/state bindings even after rehashing, forged witnesses and device admission.

Deferred reporting item: evaluation/history JSON stores CE and numericalGap rather than a separate lowerBound field. Reconstruct each numerical CE lower bound as `max(0, CE - numericalGap)`. Measured summaries record the derived bound explicitly; this layout omission does not invalidate the saved gap calculation.
