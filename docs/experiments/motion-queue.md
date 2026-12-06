# Persistent queue and motion benchmark

Status: v1 and calibrated v2 completed on the physical iPad on 2026-11-01. V2 workflow completed all 15 jobs; its within-distribution and known-shift gates both failed. Detailed v2 evidence is recorded below.

## Reproduction and scope

Assigned plan: `docs/superpowers/plans/2026-10-31-experiment-queue.md`. Run the `MotionProtocolIntegrationTests.test_nineJobProtocolKeepsActualInputsMatchedAndExportsEveryArm` test on the configured iPad Simulator or idle physical iPad, with parallel testing disabled. It retains a portable JSON attachment containing every job, result, input digest, configuration, control score and history. Build/test output and exported artifacts remain under `/tmp`; no user sign dataset is trained by this benchmark.

This measurement uses iOS 26.2 Simulator, Debug, CPU sparse dynamics and a CPU softmax SGD readout. It is not an iPad GPU, energy, sign-recognition, or complete-brain measurement. The graph is the registered right-eye visual patch: 560 cells, 9,464 edges, 111 L1/L2/L3 inputs and 50 T4/T5 outputs. The direct control uses the input channels without simulating the circuit.

Protocol fixed before observing scores: seeds 11/29/47; fly/shuffled/direct arms; 128 training, 64 validation and 64 test clips per seed; four balanced directions; 18 grayscale 32x32 frames; eight epochs; SGD LR 0.02, no momentum. Split-specific centers, speeds and contrasts are pinned in `MotionDirectionTask.description`. Readout features are unit-normalized. Artificial intensity/ON/OFF sampling bypasses photoreceptors; unsigned incoming-normalized frozen wiring uses decay 0.8, recurrence gain 0.3, threshold 1 and drive 2. Existing sign-model encoders and checkpoints are unchanged.

Fly/shuffled have 404 trainable readout parameters; direct has 448. Actual pixel-input digests match across arms per seed. Fly/shuffled starting-readout digests match. Validation is observational; neither checkpoint selection nor hyperparameters use held-out test scores.

## Measured scores

All values below are percentages except the final count. Each test split has 64 clips.

| Seed | Arm | Validation | Test | Reversed, original labels | Zero features | Nonzero training readout clips /128 |
|---:|---|---:|---:|---:|---:|---:|
| 11 | fly | 25 | 25 | 25 | 25 | 0 |
| 11 | shuffled | 43.75 | 3.125 | 0 | 25 | 128 |
| 11 | direct | 73.4375 | 0 | 0 | 25 | 128 |
| 29 | fly | 25 | 25 | 25 | 25 | 0 |
| 29 | shuffled | 45.3125 | 9.375 | 0 | 25 | 128 |
| 29 | direct | 71.875 | 0 | 0 | 25 | 128 |
| 47 | fly | 25 | 25 | 25 | 25 | 0 |
| 47 | shuffled | 56.25 | 9.375 | 0 | 25 | 128 |
| 47 | direct | 68.75 | 0 | 0 | 25 | 128 |

All nine motion gates fail. The preregistered gate requires test accuracy above 25%, with at least five percentage-point drops under reversed/original-label and zero-feature controls. The fly readout receives all-zero training features, with measured training feature variance 0 for every seed. This diagnoses missing usable signal at this readout for this specific frozen dynamics/encoder. It does not establish that all upstream neurons are silent or that biological wiring is generally ineffective. Shuffled/direct controls have nonzero training features but fail the held-out spatial/speed/contrast shift.

No biology advantage, bilateral admission, sign recognition or translation result is established. Keep these negative results. A separately versioned training-only activity/calibration experiment and new preregistered evaluation are needed before expansion; do not tune this protocol against the now-observed held-out scores.

### Physical iPad replication — 2026-11-01

All nine jobs completed on the M1 iPad Pro, iPadOS 27.0.1, Debug, CPU execution. Every validation/test/reversal/zero-feature/nonzero-clip value matches the table above. All nine admission gates still fail; every fly training readout has zero variance. Input digests match between arms for each seed, and starting readout digests match between fly and shuffled. No GPU kernel or energy benchmark ran.

| Arm | CPU active seconds, range | Job elapsed seconds, range | Sampled process RSS MiB, range |
|---|---:|---:|---:|
| fly | 5.462–5.468 | 7.750–8.113 | 159.594–165.078 |
| shuffled | 5.480–5.497 | 7.872–8.249 | 159.391–159.672 |
| direct | 1.504–1.515 | 3.926–4.305 | 159.531–159.625 |

All jobs reported nominal thermal state at start and end. The integration harness uses the same 4 GiB admission and 50 ms monitor as in Simulator; sampled RSS is below 512 MiB, but this does not test the product's default memory cutoff under pressure. The short run did not produce a real hot/cool transition. Physical coordinator tests exercise injected thermal/lifecycle transitions and reconstructed-store recovery; they do not prove recovery after an actual OS process kill or suspended/background GPU execution.

The initial physical test attempt exposed a device-only path alias rejection when reopening queue artifacts. Retaining the validated root spelling, with strict relative-component and symlink rejection retained, fixed it. After repair, all **49 selected physical tests passed with zero failures/skips**, including checkpoint reopening, manual controls, worker exclusion, exports and the nine-job protocol. Xcode reported audio-session main-thread runtime warnings from the existing development silent-audio path; it was not extended.

Physical report: `/tmp/slt-deploy-device-repaired-attachments-20261101/E625EB15-E303-4844-A8B4-14848B82934C.json`, SHA256 `2457578075aa53c3debbaa018119ad14a3665c129a0f60f37771b0d8c04ff7fc`. Test summary: `/tmp/slt-deploy-device-repaired-summary-20261101.json`.

### Silent-readout diagnosis — 2026-11-01

A temporary, optimized Swift CPU analysis on the Mac traced the protected graph
on **training clips only**, seeds 11/29/47 and 128 clips per seed. It compiled the
unchanged production MotionCircuit and MotionDirectionTask sources at commit
4638f31; a separate instrumented recurrence reproduced their final feature arrays
exactly for every original-gain clip in both wiring arms. No head training,
validation/test evaluation, app build/install, or iPad queue start occurred.

| Gain | Wiring | Clips with input spikes /384 | Clips with noninput spikes /384 | Clips with nonzero output vectors /384 | Output spikes, total |
|---:|---|---:|---:|---:|---:|
| 0.3, unchanged | fly | 384 | 0 | 0 | 0 |
| 0.3, unchanged | shuffled | 384 | 0 | 384 | 0 |
| 0.6, exploratory control | fly | 384 | 297 | 290 | 0 |
| 0.6, exploratory control | shuffled | 384 | 332 | 384 | 0 |

Input encoding is active. At gain 0.3 the original wiring's largest noninput
pre-reset voltage is 0.696772, below firing threshold 1. All original outputs have
shortest input distance two: their intermediate cells never spike, and the
spike-only recurrence delivers no current to the outputs. The shuffled arm has
some one-hop input/output connections; its nonzero features are passive membrane
values, not output spikes or evidence of a functioning deep spiking circuit.

Changing **only** gain from 0.3 to 0.6 in the temporary trace restores some internal
spikes and passive output features. This supports insufficient drive across the
normalized inter-neuron connections for these dynamics/stimuli. It does not prove
classification, biological validity, or a sufficient repair: 94/384 fly clips
still have zero features and no output neuron spikes. Both gains are exploratory
observations. No original protocol setting or negative result was replaced.

Artifacts: `/tmp/slt-motion-signal-diagnosis-20261101/` contains the temporary
analysis harness, source/graph/compiler provenance and both reports. Confirmed
gain-0.3 report SHA256:
`1cb800a3662a48a49948233787ef647bb6f0679cce26e36e567bcc8899d4bd25`;
gain-0.6 report SHA256:
`c73ab07a600bfd195d0f6bb690ea78489c207c82e7b738d1a62f9608bbe66163`.

A bounded training-only calibration is proposed in
`docs/superpowers/specs/2026-11-01-motion-signal-calibration-design.md`.
The user subsequently approved its fixed grid and sequential execution; results
follow below. At diagnosis time the iPad's nine pending, unarmed jobs and existing
datasets/checkpoints were only read, not modified.

### Approved training-only gain calibration — 2026-11-01

The reproducible tool in `tools/motion_calibration/` completed all **24 cases and
3,072 clip evaluations** on the Mac, with **768 exact baseline feature comparisons**
at gain 0.3. It used the unchanged Swift generator and baseline circuit. Pixel-input
digests match across all gains/arms within each seed. No labels, optimizer,
validation/test clips, iPad build/install or queue start were used. Gain 0.3 and
0.6 were already exploratory observations; the grid and activity screen were fixed
and approved before measuring the remaining gains. This is no blinded accuracy study.

Each row uses 128 training clips. Noninput spike fraction includes intermediate
and output cells; values below are **percent of cell-timestep opportunities**, not
percent of clips. Raw variance is averaged over the 100 unnormalized readout
features. Every case has zero clipped voltages.

| Gain | Arm | Seed | Nonzero output clips /128 | Mean raw variance | Noninput spikes % | Output spikes |
|---:|---|---:|---:|---:|---:|---:|
| 0.3 | fly | 11 | 0 | 0 | 0 | 0 |
| 0.3 | fly | 29 | 0 | 0 | 0 | 0 |
| 0.3 | fly | 47 | 0 | 0 | 0 | 0 |
| 0.3 | shuffled | 11 | 128 | 3.59331e-4 | 0 | 0 |
| 0.3 | shuffled | 29 | 128 | 3.47382e-4 | 0 | 0 |
| 0.3 | shuffled | 47 | 128 | 3.27325e-4 | 0 | 0 |
| 0.6 | fly | 11 | 98 | 8.93087e-5 | 0.037023 | 0 |
| 0.6 | fly | 29 | 99 | 1.09662e-4 | 0.036540 | 0 |
| 0.6 | fly | 47 | 93 | 1.04406e-4 | 0.034123 | 0 |
| 0.6 | shuffled | 11 | 128 | 1.46902e-3 | 0.024456 | 0 |
| 0.6 | shuffled | 29 | 128 | 1.41980e-3 | 0.023490 | 0 |
| 0.6 | shuffled | 47 | 128 | 1.34407e-3 | 0.021363 | 0 |
| 0.9 | fly | 11 | 128 | 1.24815e-3 | 0.227550 | 0 |
| 0.9 | fly | 29 | 128 | 1.39707e-3 | 0.224360 | 0 |
| 0.9 | fly | 47 | 128 | 1.12985e-3 | 0.208314 | 0 |
| 0.9 | shuffled | 11 | 128 | 3.32744e-3 | 0.105462 | 8 |
| 0.9 | shuffled | 29 | 128 | 3.19681e-3 | 0.113002 | 11 |
| 0.9 | shuffled | 47 | 128 | 3.05528e-3 | 0.103529 | 7 |
| 1.2 | fly | 11 | 128 | 1.03099e-2 | 0.918418 | 1 |
| 1.2 | fly | 29 | 128 | 1.12766e-2 | 0.930308 | 2 |
| 1.2 | fly | 47 | 128 | 9.70423e-3 | 0.896862 | 1 |
| 1.2 | shuffled | 11 | 128 | 5.53888e-3 | 0.237024 | 33 |
| 1.2 | shuffled | 29 | 128 | 5.38933e-3 | 0.245530 | 40 |
| 1.2 | shuffled | 47 | 128 | 5.38414e-3 | 0.228710 | 33 |

**Decision: nominate gain 0.9 for both wiring arms.** It is the smallest tested
gain meeting all approved fly-seed conditions: >=95% nonzero output clips, mean
raw variance >1e-8, noninput spike fraction >0 and <=0.25 (25%), and no clipping.
Gain 0.6 fails coverage. Gain 1.2 also passes the activity screen, but the rule
selects the smallest passing gain. Gain 0.9's fly output spikes remain **zero**;
its 100-dimensional readout receives subthreshold voltage features. This establishes
usable nonconstant activity for a candidate, not a functioning motion classifier,
biological validity or a fly-over-shuffled advantage.

The retained run took 0.938006 seconds in an optimized Mac CPU process, excluding
Swift compilation. This is neither an iPad timing nor a matched performance
comparison to the previous Debug runs. The 300-second cooperative deadline was
not reached. An earlier computation reached all cases but failed publication on a
Foundation `/tmp` alias rejection; its log is retained. A regression reproduced
that export failure, the path boundary was fixed without allowing child symlinks,
and one deliberate rerun of the unchanged grid produced the complete report.
The tool itself has no retry or broader-search loop.

Report: `/tmp/slt-motion-calibration-20261101/report.json`.
SHA256: `c3bfdc8fa3793b9f40a2c0c7ba499a131b8b3531b63e80facf805ed7b62960e2`.
Measured source commit: `967173e`; source working tree was clean for the compiler
inputs, and the report embeds graph/tool/app-source/compiler fingerprints.
Successful log: `/tmp/slt-motion-calibration-measured-repaired-20261101.log`;
failed-publication log: `/tmp/slt-motion-calibration-measured-20261101.log`.

Independent fixtures and boundary tests pass for propagation/reset/clipping,
nonfinite and malformed inputs, protected graph checksum, exact-feature parity
rejection, paired input identity, raw variance, all-seed selection boundaries,
partial timeout export, both temporary-root aliases and immutable publication.
A fresh review found two Important coverage gaps and no measured-result defect:
the intermediate population needed an independent fixture, and partial failures
needed checks after real progress. Added a three-layer hand-computed 3/2/1 spike
fixture and timeout/error cases retaining two processed clips, moments, counters,
input digest, completed cases and pending identities. Deliberate temporary
counter-loss and partial-state-loss mutations both fail these tests; the unchanged
implementation passes. These are regression coverage changes after measurement,
not another gain-grid run. No second reviewer was dispatched.

Final tool tests: all three Python command checks pass, including the Swift
diagnostic/selection/export fixtures. Full Simulator regression: **861 passed,
46 explicit GPU skips, two previously recorded download failures (909 total)**:
`DownloadIntegrationTests.test_pauseSingleTask` (Failed vs Paused), and
`test_queueProcessesNextTaskAfterCompletion` (zero tasks). Logs/summaries:
`/tmp/slt-motion-calibration-full-simulator-20261101.log`,
`/tmp/slt-motion-calibration-full-simulator-summary-20261101.json`,
`/tmp/slt-motion-calibration-review-coverage-20261101.log` and
`/tmp/slt-motion-calibration-mutation-*-20261101.log`. App and graph sources remain
unchanged; the unrelated Info.plist key reordering is excluded from the commits.

A separately versioned device experiment and newly fixed evaluation remain the
next gate; motion v1 and its failed recognition results remain unchanged.

## Measured resource scope

| Arm | CPU active seconds, range | Job elapsed seconds, range | Sampled process RSS MiB, range |
|---|---:|---:|---:|
| fly | 5.858–6.126 | 7.650–8.401 | 418.438–420.438 |
| shuffled | 5.870–5.955 | 7.746–8.577 | 414.812–420.484 |
| direct | 1.642–1.677 | 3.659–4.260 | 414.812–420.328 |

RSS is sampled at cooperative boundaries and includes the whole Simulator process; it can miss transient peaks. Active time covers measured CPU operations; elapsed includes preparation, publication and waits. The integration harness admits 4 GiB to isolate unrelated retained test-host memory and monitors at 50 ms. Product defaults remain 512 MiB and 1-second monitoring. These data do not certify the product memory admission on physical hardware or predict iPad timing.

## Workflow and verification

Open Training → Motion experiments (no downloaded/selected dataset required), add the finite protocol, then Start. Add is disabled while armed/busy; an armed batch cannot grow. Each admitted job has explicit epoch/update/active/elapsed/RSS/recovery budgets. Defaults:8 epochs, 1,024 updates, 120 active seconds, 600 elapsed seconds, 512 MiB RSS and two attempts. Elapsed budgets include cooling and manual pauses.

One reservation spans actual operation return for queued work, manual model training, checkpoint loading, benchmarks, inference and Vision extraction. Stopped loaders/extraction tasks retain admission until they return. Manual Pause/Stop dominate cooling and foreground return. Background/inactive scenes park the queue; foreground windows retain keep-awake ownership through temporary inactivity. No new background-GPU entitlement or silent-audio extension was added.

Atomic manifests carry an interrupted-publication attention gate; checkpoint generations are immutable. Recovery uses completed epochs with full readout/SGD configuration and deterministic ordering; partial epochs replay within remaining budgets. Result generations bind job, configuration and attempt identity. Source sign checkpoints/datasets are never migrated or deleted. Durable compute progress and checkpoint times are separate from liveness heartbeats; stopping operations keep heartbeat evidence until actual return.

Export writes portable JSON, properly quoted metric CSV and sanitized bounded diagnostic NDJSON copies. It does not read live model weights. Missing/partial diagnostic copies are reported. Lifecycle/keep-awake/lease transitions preserve their observation times; injected timer adapters are labeled separately from the shared UIKit adapter.

Final full Simulator regression after the device path repair: **861 passed, 46 explicit GPU skips, two pre-existing download failures (909 total)**: `DownloadIntegrationTests.test_pauseSingleTask` (Failed vs Paused), and `test_queueProcessesNextTaskAfterCompletion` (zero tasks). Both were recorded before this work. Summary: `/tmp/slt-deploy-path-full-simulator-summary-20261101.json`. Native landscape/portrait/compact captures were inspected. The independent review's armed-cohort-extension and missing-stopping-heartbeat findings reproduced RED and pass after fixes. No second review was dispatched; the fix pass is verified by regressions and the full suite.

Signed deployment and preservation evidence are recorded in docs/status.md. Fresh before/after comparisons preserve all 282 checkpoint and 32 original experiment file hashes, all logical database rows, and names/sizes/modification times for 12,684 payload files. Payload bytes were not rehashed. Real sustained thermal transitions and actual OS-kill checkpoint recovery remain unmeasured; portable export and reconstructed-store recovery passed on physical hardware.

Normal foreground launch with no training recorded the real shared-UIKit idle-timer request enabled. Approximately 186 seconds later the same app process survived, the display reported activeOn, and no background/compute-start event intervened. The Auto-Lock interval is unknown; no overnight claim is made. The app was left open. The development profile expires 2026-11-07 at 19:11 IST and requires renewed signing thereafter.

## Retained evidence

- `/tmp/slt-queue-final-full-tests.log` and `/tmp/slt-queue-final-full-summary.json`
- `/tmp/slt-queue-final-device-build.log`
- `/tmp/slt-queue-motion-activity-report.json` and `/tmp/slt-queue-nine-motion-report.json`
- `/tmp/slt-queue-final-layouts/` native captures
- SHA256 of the activity report used for the tables: `1a645cd9f6f6588e1e558abe3d3e3ce4d6b9494f092f59e761da389854f20593`

The later bilateral sparse GPU parity/selector, isolated-sign and selective-expansion stages remain unopened. The failed motion gate blocks model expansion; sustained hot/cool and OS-kill recovery remain workflow acceptance gaps.

## Calibrated motion learning v2 — physical cohort, 2026-11-01

Source: `921be21`; M1 iPad Pro, iPadOS 27.0.1, Debug, CPU sparse frozen circuit and CPU SGD head. The approved single 15-job cohort completed; no parameter search, extra scientific run, build or install followed its start.

Cohort: `E258DD8C-0089-43C3-AE8C-663E584069DD`; start UTC 2026-11-01T09:44:19.646327+00:00.


Both preregistered gates failed. Fly gain 0.9 learned the familiar distribution: ID scores were 58/64, 49/64 and 53/64, versus 16/64 for gain 0.3. Its fresh training activity screen passed for all three seeds. However, repeating only the final frame scored **64/64, 63/64 and 64/64**, exceeding the normal-sequence scores. The required normal-minus-final-repeat margin of at least 4/64 therefore failed on every seed. This is consistent with an endpoint shortcut; it does not demonstrate reliable temporal motion recognition.

Known-shift fly scores were **7/64, 9/64 and 4/64** (10.94%, 14.06%, 6.25%). Every seed failed normal accuracy, at least one direction, epoch-zero gain, test-loss improvement, each temporal/zero-control margin, opposite-reversal accuracy and gain-0.9-versus-0.3 improvement. The direct positive control reached 64/64 ID on all seeds but 0/64 under the known shift. Shuffled controls remain mandatory comparisons; these results do not establish a fly-wiring advantage.

| Seed | ID right/left/down/up correct, each /16 | Shift right/left/down/up correct, each /16 | ID gate | Shift gate |
|---:|---|---|---|---|
| 71 | 16 / 16 / 12 / 14 | 6 / 0 / 1 / 0 | Failed final-repeat margin | Failed |
| 89 | 13 / 11 / 10 / 15 | 8 / 0 / 0 / 1 | Failed final-repeat margin | Failed |
| 107 | 15 / 16 / 10 / 12 | 4 / 0 / 0 / 0 | Failed final-repeat margin | Failed |

No bilateral expansion, isolated sign run, graph expansion, new gain/seed/epoch search or checkpoint publication followed. Another bounded, approved study must address the endpoint shortcut and nuisance-shift failure before expansion.

All tests below have 64 balanced clips. Counts are correct predictions. Loss is cross-entropy with a fixed head; training losses use 128 clips.

| Seed | Condition | Train CE, initial → final | ID initial → final /64 | Shift initial → final /64 | ID CE, initial → final | Shift CE, initial → final |
|---:|---|---:|---:|---:|---:|---:|
| 71 | fly09 | 1.386929 → 0.872649 | 16 → 58 | 16 → 7 | 1.387870 → 0.884777 | 1.385043 → 1.556311 |
| 71 | shuffled09 | 1.386536 → 0.509314 | 19 → 62 | 19 → 2 | 1.386792 → 0.520545 | 1.387851 → 1.797535 |
| 71 | direct | 1.381944 → 0.283239 | 2 → 64 | 14 → 0 | 1.382891 → 0.292484 | 1.387930 → 1.358487 |
| 71 | fly03 | 1.386325 → 1.386357 | 16 → 16 | 16 → 16 | 1.386325 → 1.386357 | 1.386325 → 1.386357 |
| 71 | shuffled03 | 1.386976 → 0.485887 | 18 → 62 | 17 → 5 | 1.387799 → 0.490761 | 1.387873 → 1.803610 |
| 89 | fly09 | 1.387508 → 0.833665 | 11 → 49 | 18 → 9 | 1.388045 → 0.955782 | 1.386127 → 1.518694 |
| 89 | shuffled09 | 1.383691 → 0.495809 | 15 → 60 | 9 → 9 | 1.383281 → 0.564422 | 1.387682 → 1.709116 |
| 89 | direct | 1.391333 → 0.289639 | 13 → 64 | 15 → 0 | 1.389990 → 0.313644 | 1.384043 → 1.334224 |
| 89 | fly03 | 1.386302 → 1.386387 | 16 → 16 | 16 → 16 | 1.386302 → 1.386387 | 1.386302 → 1.386387 |
| 89 | shuffled03 | 1.383196 → 0.455017 | 14 → 60 | 9 → 3 | 1.383060 → 0.531217 | 1.387491 → 1.718847 |
| 107 | fly09 | 1.386478 → 0.935614 | 10 → 53 | 18 → 4 | 1.385778 → 0.950166 | 1.387671 → 1.526590 |
| 107 | shuffled09 | 1.382172 → 0.481296 | 18 → 61 | 14 → 5 | 1.382213 → 0.502394 | 1.386743 → 1.618675 |
| 107 | direct | 1.387152 → 0.291154 | 2 → 64 | 12 → 0 | 1.387581 → 0.293075 | 1.386281 → 1.314079 |
| 107 | fly03 | 1.386316 → 1.386421 | 16 → 16 | 16 → 16 | 1.386316 → 1.386421 | 1.386316 → 1.386421 |
| 107 | shuffled03 | 1.381347 → 0.463829 | 31 → 62 | 14 → 5 | 1.381163 → 0.457607 | 1.386643 → 1.605728 |

### idTest temporal controls

| Seed | Condition | Normal | Reversed/original | Reversed/opposite | Final repeat | Endpoint permutation | Zero |
|---:|---|---:|---:|---:|---:|---:|---:|
| 71 | fly09 | 58 | 2 | 54 | 64 | 27 | 16 |
| 71 | shuffled09 | 62 | 1 | 59 | 59 | 28 | 16 |
| 71 | direct | 64 | 0 | 64 | 0 | 55 | 16 |
| 71 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 71 | shuffled03 | 62 | 0 | 61 | 57 | 30 | 16 |
| 89 | fly09 | 49 | 5 | 52 | 63 | 21 | 16 |
| 89 | shuffled09 | 60 | 1 | 58 | 59 | 23 | 16 |
| 89 | direct | 64 | 0 | 64 | 0 | 55 | 16 |
| 89 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 89 | shuffled03 | 60 | 0 | 57 | 57 | 26 | 16 |
| 107 | fly09 | 53 | 4 | 52 | 64 | 23 | 16 |
| 107 | shuffled09 | 61 | 0 | 62 | 59 | 24 | 16 |
| 107 | direct | 64 | 0 | 64 | 0 | 55 | 16 |
| 107 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 107 | shuffled03 | 62 | 0 | 62 | 59 | 28 | 16 |

### shiftTest temporal controls

| Seed | Condition | Normal | Reversed/original | Reversed/opposite | Final repeat | Endpoint permutation | Zero |
|---:|---|---:|---:|---:|---:|---:|---:|
| 71 | fly09 | 7 | 7 | 13 | 23 | 11 | 16 |
| 71 | shuffled09 | 2 | 0 | 8 | 17 | 0 | 16 |
| 71 | direct | 0 | 0 | 0 | 3 | 14 | 16 |
| 71 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 71 | shuffled03 | 5 | 1 | 8 | 16 | 0 | 16 |
| 89 | fly09 | 9 | 9 | 8 | 25 | 14 | 16 |
| 89 | shuffled09 | 9 | 0 | 13 | 24 | 2 | 16 |
| 89 | direct | 0 | 0 | 0 | 4 | 13 | 16 |
| 89 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 89 | shuffled03 | 3 | 0 | 8 | 26 | 2 | 16 |
| 107 | fly09 | 4 | 4 | 11 | 26 | 11 | 16 |
| 107 | shuffled09 | 5 | 0 | 9 | 27 | 1 | 16 |
| 107 | direct | 0 | 0 | 0 | 7 | 19 | 16 |
| 107 | fly03 | 16 | 16 | 16 | 16 | 16 | 16 |
| 107 | shuffled03 | 5 | 0 | 9 | 27 | 0 | 16 |

### Activity and resources

| Seed | Condition | Nonzero /128 | Raw variance | Noninput spike fraction | Output spikes | Active s | Elapsed s | Sampled process RSS MiB |
|---:|---|---:|---:|---:|---:|---:|---:|---:|
| 71 | fly09 | 128 | 0.0012281816 | 0.00231707034 | 0 | 11.694 | 15.674 | 108.516 |
| 71 | shuffled09 | 128 | 0.00330949012 | 0.00117448497 | 5 | 11.769 | 15.873 | 108.703 |
| 71 | direct | 128 | 0.000145149481 | 0 | 0 | 2.592 | 6.722 | 109.078 |
| 71 | fly03 | 0 | 0 | 0 | 0 | 11.757 | 16.002 | 109.688 |
| 71 | shuffled03 | 128 | 0.000353172828 | 0 | 0 | 11.740 | 16.031 | 109.812 |
| 89 | fly09 | 128 | 0.00131140693 | 0.00218753867 | 0 | 11.759 | 16.156 | 109.844 |
| 89 | shuffled09 | 128 | 0.00309729399 | 0.00114065207 | 9 | 11.756 | 16.286 | 109.891 |
| 89 | direct | 128 | 0.000135301665 | 0 | 0 | 2.590 | 7.096 | 109.969 |
| 89 | fly03 | 0 | 0 | 0 | 0 | 11.627 | 16.166 | 110.000 |
| 89 | shuffled03 | 128 | 0.000351640331 | 0 | 0 | 11.625 | 16.293 | 110.125 |
| 107 | fly09 | 128 | 0.00137958468 | 0.00221557164 | 0 | 11.632 | 16.344 | 110.156 |
| 107 | shuffled09 | 128 | 0.00318093863 | 0.00107298627 | 8 | 11.611 | 16.434 | 110.250 |
| 107 | direct | 128 | 0.000137842458 | 0 | 0 | 2.563 | 7.464 | 110.281 |
| 107 | fly03 | 0 | 0 | 0 | 0 | 11.629 | 16.634 | 110.297 |
| 107 | shuffled03 | 128 | 0.000338066643 | 0 | 0 | 11.637 | 16.686 | 110.391 |

Full per-class recalls/confusions, histories, model/configuration/input/control/order/head hashes, activity by cell type and sampled resources are retained in the immutable portable JSON and flattened CSV. Host checks verify artifact SHA256, checkpoint position/history, finite weights and matched actual input/control/order identities for every seed.

JSON: `/tmp/slt-motion-v2-observe-05/exports/656495D3-67CD-4BD6-8F5E-4C5980AD2697.json`, SHA256 `33bc57d6da4f185ce8a4d7182c591078b11058a9d2f85b5c10fe2ee043c8cb83`.
CSV: `/tmp/slt-motion-v2-observe-05/exports/656495D3-67CD-4BD6-8F5E-4C5980AD2697.csv`, SHA256 `5c1f47469bd4069439fb9a191f84d7a075d6a629bce518f3b01780bd2af9f97c`.
NDJSON: `/tmp/slt-motion-v2-observe-05/exports/656495D3-67CD-4BD6-8F5E-4C5980AD2697.ndjson`, SHA256 `1ab97bad380497a08e13aa0a1176fc7a6cd07175c5c5255b16ff2a360f3806b8`.

### Workflow, verification and preservation

The cohort ran from 09:44:19.646 UTC until the final admission probe returned at 09:48:14.720 UTC, **235.074 seconds** (15:14:19–15:18:14 IST). All 15 jobs completed eight epochs and 1,024 productive/charged updates, with one attempt each: 15,360 updates total, no replay or automatic retry. The queue disarmed with the selected cohort retained and all nine original jobs still pending. Every job stayed below its approved active/elapsed/RSS limits. Sampled whole-process RSS ranged from **108.516 to 110.391 MiB**; this is CPU execution, without a GPU or energy measurement.

Diagnostics contain 200 nominal thermal heartbeats, no runtime error, no scene-inactive/background event during the cohort, maximum one concurrent compute owner and no owner left held. Sixteen matched reservation/release pairs comprise the 15 jobs plus the final empty admission probe. Keep-awake remained requested/actual true, returning to one foreground-window owner after training. Final read-only checks show PID 1255, active display and no passcode requirement. This short nominal run supports foreground reliability for this cohort; sustained hot/cool behavior, genuine OS-kill recovery and long-term unattended operation remain unmeasured. Thermal Pause/Resume and manual priority were exercised using injected physical policy fixtures. The exported `thermalStart` field samples the start of head training **after encoding**, rather than the whole job's start; diagnostics cover the job interval.

Verification: 34 focused executor/protocol/activity/result/store checks and 64 queue/launch/export/lease/thermal checks passed. Full Simulator suite: **945 total, 897 passed, 46 skipped, two existing DownloadIntegrationTests failures** (`test_pauseSingleTask`: Failed vs Paused; `test_queueProcessesNextTaskAfterCompletion`: zero active tasks). Signed build and strict signature verification passed. Physical policy/synthetic fixtures: **50 passed, zero failed, one Simulator-only native-layout skip**; real integration protocols were excluded from that fixture invocation. One independent whole-change review found no Critical/Important issue. Minor historical-CSV limitation: after switching to a later cohort, older rows would lose their selected-cohort column; the initial immutable export above is correctly identified and JSON retains provenance.

Fresh before-install, after-normal-launch, after-fixture and after-run receipts confirm all **282 checkpoint files / 123,612,386 bytes** and **32 preexisting experiment files / 15,441,992 bytes** have unchanged SHA256. All eight logical SQLite tables match: two datasets, 4,257 videos, 4,257 feature sets, 277 labels and 29 sign training runs, plus shared relationships/cache/primary-key rows. All **12,684 payload files** retain path, size and modification time; payload video bytes were not individually rehashed. All nine original job objects are structurally identical. V2 added its own immutable checkpoints/results/export generations. The app remains open, idle and unarmed; nothing was uninstalled or cleared.

Preservation comparison: `/tmp/slt-motion-v2-after-run/preservation-comparison.json`. Device fixtures: `/tmp/slt-motion-v2-device-fixtures-summary.json`. Full suite: `/tmp/slt-motion-v2-full-summary.json`. Physical diagnostic summary: `/tmp/slt-motion-v2-physical-diagnostics-summary.json`. Native layout captures: `/tmp/slt-motion-v2-layouts/`. Bounded protocol/spec: `docs/superpowers/specs/2026-11-01-motion-learning-v2-design.md`.

## Training-free periodic motion audit — 2026-11-01

The approved single Mac-only audit **passed**. It completed 3,840 clips across
three seeds and five panels, without running a neural model, optimizer, graph,
app build, device query/install or queue operation. Source: `2907c49`.

The old renderer's endpoint problem was structural: its training midpoints lie
in [13.5,17.5], while final travel is 5.525...6.8 pixels. Four disjoint endpoint
strips reveal the label without motion. The follow-up uses a new period-8
Gaussian field and the complete 8x8 phase lattice, with shared nuisance draws
across all four directions. This is a separate periodic benchmark, not a rerun
or repair of the original finite-canvas task.

Every fixed-frame index has exactly the same actual Float32 pixel-hash multiset
for all four labels: **270/270 frame-index checks**, comprising 1,080 class
histograms, each with 64 distinct frames. This establishes an exact **25% static
fixed-frame accuracy bound** on these complete panels for any deterministic
classifier. It is a structural statement, not a measured neural accuracy.

A metadata-free correlation oracle searched the eight preregistered cardinal
speed-1/speed-2 displacements using adjacent pixels. It recovered direction AND
speed for **3,840/3,840** clips with zero ambiguity. Every best MSE was zero;
minimum second-best gap was **0.006283564823731239**, above the fixed 1e-8 gate.
No candidate, seed, threshold or stimulus changed after these outcomes.

| Panel | Clips | Single-frame balance, all 18 indices | Correct direction and speed | Ambiguous | Minimum oracle gap |
|---|---:|---|---:|---:|---:|
| reference | 768 | Exact | 768 | 0 | 0.0130113005245 |
| phase-only | 768 | Exact | 768 | 0 | 0.0133184505003 |
| speed-only | 768 | Exact | 768 | 0 | 0.0130113005245 |
| contrast-only | 768 | Exact | 768 | 0 | 0.00628356482373 |
| speed-and-contrast | 768 | Exact | 768 | 0 | 0.00628356482373 |

Each direction has 960 clips. Speeds 1 and 2 have 2,304 and 1,536 clips respectively.
Shared-high/low-contrast panels and the fractional-phase-only panel preserve
frame balance. Host verification recomputed order digests, all confusion/count
and oracle-margin summaries, both exported-file hashes and every compiled source
hash. The previous v2 JSON still has its original SHA256.

Audit computation: **4.045301 seconds**. Total through compilation and final
publication: **9.867157 seconds**; the receipt truthfully records
9.866567 seconds *before* its final commit. Peak sampled audit-process RSS:
**10.96875 MiB**, below the 512 MiB cutoff. Compiler/Python memory and device/GPU
performance are not included. The five-minute overall budget was respected;
there was no rerun, partial completion or retry.

Tests: eight Swift fixture groups, 11 Python runner regressions and three
unchanged calibration-host tests passed. The single independent source review
identified three failure-path issues: SIGTERM child cleanup, acceptance after
summary failure, and finalization budget accounting. A RED/GREEN fix pass covered
all three, including Python selectors swallowing InterruptedError. No full audit
ran before those repairs. Evidence/summary now publish before a closing acceptance
receipt; a failed export or late commit cannot establish acceptance. Existing files
and symlinks are not overwritten, and failed provisional receipts retain their
bytes privately. No new full Simulator result is claimed; product sources are
unchanged and the previously documented app-test baseline remains historical.

The audit proves fixed-frame balance and pixel-level solvability for this
periodic stimulus. It does **not** establish that the frozen fly circuit, shuffled
control or existing direct readout can learn it. Unordered-frame/permutation
shortcuts and neural robustness remain to be tested. It does not reproduce the
old finite-canvas position shift. Both v2 learning gates remain failed; bilateral,
sign and graph expansion remain gated. A separately fixed small learning study
with mandatory controls is the next experimental boundary.

Artifacts (all under `/tmp/slt-motion-benchmark-audit-20261101/`):

- `report.json`: authoritative closing receipt, SHA256
  `6e17299f45d7fafa1a138f3c77119e3cc967c8bd76a3eb46df454f46e1407606`.
- `report.evidence.json`: all clip/panel/oracle/count/input/order/provenance data,
  SHA256 `9e0b1e8dbf51bbfe99ea013a7d3e3cb0c5870922bbc198940df17322bdf3fb1f`.
- `report.summary.txt`: concise outcome, SHA256
  `1a85564b8ffeb02cf3f448b46b73e04991457fedfa301e3ae61088f55a4dde9e`.
- `report.invocation.json`: one-shot invocation receipt.
- `verification.json`: independent post-run validation summary.

Approved spec: `docs/superpowers/specs/2026-11-01-motion-benchmark-audit-design.md`.
Tool/fixture instructions: `tools/motion_benchmark_audit/README.md`.

## Periodic motion learning v3 — 2026-11-02

The approved **single Mac pilot completed all nine jobs with valid evidence; device admission failed**. Source `68ff226ca5611a54e51e61b94d7958cebf8cd136`. No model parameter, seed, gain, epoch budget or gate changed after results. There was no automatic retry, second pilot, app edit/build, device query/install, recovery probe, iPad cohort or graph/sign expansion. Conditional plan Tasks4–7 are **NOT ADMITTED**.

Each job trained the existing softmax head for eight complete epochs and2,048 productive updates on the unchanged frozen circuit or direct representation. The study retained72 full epoch states, nine full results and three input manifests:84 referenced artifacts. It completed73,728 feature encodings and18,432 SGD updates. The5,376 unique normal source clips cover three seeds × seven256-clip complete phase partitions. These are deterministic phase panels, not independent natural videos.

All actual normal-pixel partition identities were disjoint, matched across arms, and bound to source IDs/actual UInt64 raster seeds. Every one of378 fixed-frame checks (1,512 class histograms) had identical64-frame distributions across four labels. Training/order/head/graph/wiring identities and every saved checkpoint were verified independently. No full pixel-oracle audit was repeated.

### Measured learning

Final correct counts out of256. The fixed fly acceptance threshold is192/256, with at least40/64 correct in every class and the other separate learning/temporal/robustness requirements. Direct111 is a representation baseline; its failure does not make the task invalid.

| Seed | Arm | Fixed-head train CE, original → final | ID | Phase | Speed | Contrast | Speed+contrast |
|---|---|---|---:|---:|---:|---:|---:|
| 181 | fly | 1.386118324 → 1.378514986 | 66 | 71 | 55 | 70 | 63 |
| 181 | shuffled | 1.38679443 → 1.347142335 | 94 | 103 | 100 | 83 | 83 |
| 181 | direct | 1.386389298 → 1.386591694 | 64 | 64 | 64 | 64 | 64 |
| 199 | fly | 1.386315136 → 1.377114069 | 70 | 70 | 73 | 55 | 68 |
| 199 | shuffled | 1.386828956 → 1.369349917 | 84 | 69 | 72 | 43 | 48 |
| 199 | direct | 1.386460727 → 1.386170946 | 63 | 61 | 62 | 61 | 62 |
| 227 | fly | 1.386327537 → 1.38062863 | 57 | 51 | 52 | 64 | 71 |
| 227 | shuffled | 1.385975496 → 1.351834919 | 70 | 79 | 84 | 64 | 62 |
| 227 | direct | 1.386330638 → 1.387495745 | 64 | 64 | 64 | 64 | 64 |

Every fly seed failed ID and each of its four perturbation panels: **15/15 fly panel gates failed**. All failed accuracy, per-class recall, improvement over initialization and normal-minus-sorted margin. Several perturbations also failed to reduce test CE. No averaging, checkpoint selection or validation tuning was used. All three fly training activity and fixed-head training-CE requirements passed.

| Fly seed | ID original → final correct | Final per-class correct (right,left,down,up; each /64) | ID CE original → final | Sorted correct | Normal − sorted |
|---|---:|---|---|---:|---:|
| 181 | 50 → 66 | 0,8,16,42 | 1.386268186 → 1.384702419 | 69 | -3 |
| 199 | 58 → 70 | 1,22,47,0 | 1.386596218 → 1.383774423 | 57 | 13 |
| 227 | 64 → 57 | 5,0,0,52 | 1.386070358 → 1.38382404 | 54 | 3 |

Fly ID scores were25.78%,27.34%,22.27%, around the25% four-class reference. The matched shuffled representation scored94,84,70 correct on ID; no fly-wiring benefit is established. These counts do not establish statistical superiority from one shuffled graph. The measurements show failure of this frozen representation/head/training protocol to meet its fixed gates; they do not identify representation capacity, head capacity or training duration as the unique cause.

### Temporal controls and signal activity

All45 result panels passed structural integrity: first-frame,final-frame and zero-feature controls each scored exactly64/256. Reversed/opposite confusion equaled normal confusion exactly; maximum CE difference was1.7763568394002505e-15. Canonically sorted-frame scores ranged49–86/256, below128/256. Interior permutations retained endpoints and are reported descriptively. They were not used as an independent gate or proof of full sequence-order reasoning.

Every fly training clip produced nonzero features. Input signal and internal spiking were present, with no clipping. Output neurons still emitted zero spikes; the circuit readout includes their passive final voltages. Active signals did not produce robust direction decoding under this protocol.

| Seed | Arm | Nonzero training clips /256 | Raw mean variance | Noninput spike fraction | Clipped voltages |
|---|---|---:|---:|---:|---:|
| 181 | fly | 256 | 0.00289732921348 | 0.0247328167533 | 0 |
| 181 | shuffled | 256 | 0.0127763327069 | 0.0117989823064 | 0 |
| 181 | direct | 256 | 2.67472890838e-05 | 0 | 0 |
| 199 | fly | 256 | 0.00368379353869 | 0.030650674338 | 0 |
| 199 | shuffled | 256 | 0.0131269352674 | 0.014040653613 | 0 |
| 199 | direct | 256 | 3.24675217784e-05 | 0 | 0 |
| 227 | fly | 256 | 0.00235454375966 | 0.0198463792997 | 0 |
| 227 | shuffled | 256 | 0.0115152912384 | 0.00982700754764 | 0 |
| 227 | direct | 256 | 2.1673858803e-05 | 0 | 0 |

All final controls below use the same final head, without retraining. Full original/final train/test losses, confusions, recalls, validation histories, weights, activity by population/type, source/control/frame/feature/order/permutation identities and checkpoint states are retained in the immutable artifacts. Counts in this table are out of256.

| Seed | Arm | Panel | Original correct | Final correct | Final class correct | Final CE | Reverse original/opposite | First / final / sorted / permuted / zero |
|---|---|---|---:|---:|---|---:|---|---|
| 181 | fly | id | 50 | 66 | 0,8,16,42 | 1.384702419 | 57/66 | 64 / 64 / 69 / 64 / 64 |
| 181 | fly | phase | 57 | 71 | 0,10,14,47 | 1.383235181 | 56/71 | 64 / 64 / 60 / 62 / 64 |
| 181 | fly | speed | 43 | 55 | 0,2,0,53 | 1.390337673 | 58/55 | 64 / 64 / 65 / 62 / 64 |
| 181 | fly | contrast | 66 | 70 | 7,17,22,24 | 1.387395579 | 67/70 | 64 / 64 / 76 / 61 / 64 |
| 181 | fly | speed-and-contrast | 56 | 63 | 4,14,18,27 | 1.390223738 | 56/63 | 64 / 64 / 81 / 65 / 64 |
| 181 | shuffled | id | 59 | 94 | 13,35,19,27 | 1.36504267 | 78/94 | 64 / 64 / 86 / 80 / 64 |
| 181 | shuffled | phase | 54 | 103 | 9,25,25,44 | 1.360420148 | 79/103 | 64 / 64 / 75 / 84 / 64 |
| 181 | shuffled | speed | 66 | 100 | 12,41,11,36 | 1.366681447 | 78/100 | 64 / 64 / 82 / 95 / 64 |
| 181 | shuffled | contrast | 55 | 83 | 4,22,31,26 | 1.388942523 | 72/83 | 64 / 64 / 72 / 79 / 64 |
| 181 | shuffled | speed-and-contrast | 51 | 83 | 6,24,27,26 | 1.38806336 | 82/83 | 64 / 64 / 81 / 89 / 64 |
| 181 | direct | id | 46 | 64 | 0,0,0,64 | 1.386518358 | 64/64 | 64 / 64 / 64 / 62 / 64 |
| 181 | direct | phase | 49 | 64 | 0,0,0,64 | 1.38669781 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 181 | direct | speed | 59 | 64 | 0,0,0,64 | 1.386777572 | 64/64 | 64 / 64 / 64 / 66 / 64 |
| 181 | direct | contrast | 46 | 64 | 0,0,0,64 | 1.386529678 | 64/64 | 64 / 64 / 64 / 66 / 64 |
| 181 | direct | speed-and-contrast | 59 | 64 | 0,0,0,64 | 1.386781752 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 199 | fly | id | 58 | 70 | 1,22,47,0 | 1.383774423 | 67/70 | 64 / 64 / 57 / 73 / 64 |
| 199 | fly | phase | 59 | 70 | 0,18,52,0 | 1.384048669 | 65/70 | 64 / 64 / 53 / 64 / 64 |
| 199 | fly | speed | 57 | 73 | 1,29,43,0 | 1.385283788 | 73/73 | 64 / 64 / 54 / 66 / 64 |
| 199 | fly | contrast | 67 | 55 | 1,17,34,3 | 1.392780578 | 57/55 | 64 / 64 / 56 / 67 / 64 |
| 199 | fly | speed-and-contrast | 62 | 68 | 2,35,31,0 | 1.387009259 | 61/68 | 64 / 64 / 56 / 68 / 64 |
| 199 | shuffled | id | 77 | 84 | 20,9,52,3 | 1.369335431 | 58/84 | 64 / 64 / 57 / 66 / 64 |
| 199 | shuffled | phase | 80 | 69 | 6,7,44,12 | 1.377891868 | 66/69 | 64 / 64 / 58 / 55 / 64 |
| 199 | shuffled | speed | 64 | 72 | 2,17,45,8 | 1.379256975 | 65/72 | 64 / 64 / 60 / 71 / 64 |
| 199 | shuffled | contrast | 70 | 43 | 2,4,31,6 | 1.386246975 | 49/43 | 64 / 64 / 56 / 44 / 64 |
| 199 | shuffled | speed-and-contrast | 76 | 48 | 1,6,33,8 | 1.385707767 | 46/48 | 64 / 64 / 53 / 43 / 64 |
| 199 | direct | id | 61 | 63 | 0,13,50,0 | 1.386346216 | 64/63 | 64 / 64 / 70 / 79 / 64 |
| 199 | direct | phase | 61 | 61 | 0,10,51,0 | 1.386275791 | 63/61 | 64 / 64 / 71 / 72 / 64 |
| 199 | direct | speed | 66 | 62 | 0,11,51,0 | 1.386457807 | 62/62 | 64 / 64 / 72 / 68 / 64 |
| 199 | direct | contrast | 61 | 61 | 0,13,48,0 | 1.386349245 | 64/61 | 64 / 64 / 78 / 70 / 64 |
| 199 | direct | speed-and-contrast | 67 | 62 | 0,11,51,0 | 1.386457635 | 62/62 | 64 / 64 / 75 / 62 / 64 |
| 227 | fly | id | 64 | 57 | 5,0,0,52 | 1.38382404 | 59/57 | 64 / 64 / 54 / 51 / 64 |
| 227 | fly | phase | 66 | 51 | 0,0,0,51 | 1.386584089 | 55/51 | 64 / 64 / 49 / 49 / 64 |
| 227 | fly | speed | 64 | 52 | 1,0,0,51 | 1.385492951 | 49/52 | 64 / 64 / 53 / 53 / 64 |
| 227 | fly | contrast | 65 | 64 | 18,0,0,46 | 1.393581703 | 67/64 | 64 / 64 / 60 / 60 / 64 |
| 227 | fly | speed-and-contrast | 64 | 71 | 17,0,0,54 | 1.38817084 | 69/71 | 64 / 64 / 52 / 65 / 64 |
| 227 | shuffled | id | 64 | 70 | 39,0,3,28 | 1.384640339 | 74/70 | 64 / 64 / 79 / 76 / 64 |
| 227 | shuffled | phase | 64 | 79 | 25,0,4,50 | 1.371071868 | 84/79 | 64 / 64 / 79 / 81 / 64 |
| 227 | shuffled | speed | 64 | 84 | 36,0,7,41 | 1.369663164 | 72/84 | 64 / 64 / 67 / 79 / 64 |
| 227 | shuffled | contrast | 67 | 64 | 0,0,0,64 | 1.390282711 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 227 | shuffled | speed-and-contrast | 65 | 62 | 0,0,0,62 | 1.388894911 | 64/62 | 64 / 64 / 63 / 65 / 64 |
| 227 | direct | id | 70 | 64 | 0,0,0,64 | 1.38748771 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 227 | direct | phase | 72 | 64 | 0,0,0,64 | 1.387484412 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 227 | direct | speed | 62 | 64 | 0,0,0,64 | 1.387741241 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 227 | direct | contrast | 69 | 64 | 0,0,0,64 | 1.387516081 | 64/64 | 64 / 64 / 64 / 64 / 64 |
| 227 | direct | speed-and-contrast | 64 | 64 | 0,0,0,64 | 1.387768147 | 64/64 | 64 / 64 / 64 / 64 / 64 |

### Execution, checks and boundaries

One sequential Mac CPU study took **38.434804 seconds**; total through compilation,execution,independent validation and closing publication was **57.726220 seconds**, within600s. The closing receipt records57.725674 seconds before its final commit. Peak sampled study-process RSS was **49.09375 MiB**, below512MiB. Compiler/Python memory, GPU speed/energy and iPad performance were not measured. Start receipt:2026-11-02T03:58:39.295232Z (09:28:39.295 IST).

V3 checks:21 Swift fixture groups and10 Python tests passed. They cover independent synthetic separability, full-state resume equivalence, validation isolation, actual seed/order/head/control identities, fixed threshold boundaries, complete/missing/duplicate/mismatched matrices, process-group timeout cleanup, resource limits, invocation exclusivity, no-overwrite state publication and failed/late exports. Existing unchanged tools also passed: eight audit Swift groups/11 Python tests and calibration Swift fixtures/three Python tests. No new Simulator/app-wide result is claimed; the previously documented two DownloadIntegrationTests failures remain a historical baseline.

One independent whole-host source review found two Important boundary defects. Both were repaired in a single RED/GREEN pass before the scientific invocation: the Swift CLI now shares the/tmp contract instead of assuming the per-user Foundation temporary directory; archival ENOSPC cannot prevent withdrawal of an owned provisional acceptance receipt. Evidence remains immutable, and rejected receipts preserve the original receipt JSON if private archival publication fails. No Critical or deferred Minor finding remained. Frozen audit/calibration/product sources were unchanged.

Independent Python verification reconstructed all seed nuisances,orders,permutations and original heads, validated all84 referenced artifacts and full-state histories, and recomputed the complete gate matrix. The closing receipt has `accepted=true` for valid completed execution and `deviceAdmitted=false` for the failed scientific gates. The retained global invocation claim prevents an implicit rerun.

### Scope rulings and unmeasured risks

- Learning/runtime judgments come from this measured pilot, rather than source review alone; source inspection cannot establish learnability.

- Conditional device tasks remain unimplemented because host admission failed; iPad replication and genuine termination/recovery remain unmeasured.

- Older/tmp reports were unavailable on resumption. Their hashes remain historical documentation; their raw bytes could not be verified again.

- App-wide build health,foreground locking,manual/thermal device behavior and current device state were outside this host stage. No app/device state was changed by these commands, and this experiment provides no new evidence about those behaviors.

- Power-loss durability was not established. Host states were fsynced and tested for bounded interruption/export handling; work beyond those verified boundaries may still be lost on power failure.

No tuning, larger graph,bilateral/sign model,publication,device build/install or additional trial followed. The next scientific decision requires a separately fixed design for improving motion decoding; the present result does not authorize expansion.

### Artifacts

All new raw artifacts are under `/tmp/slt-periodic-motion-v3-20261102/`; temporary storage may later be cleared. This repository record preserves measured summaries and hashes, not a permanent copy of all raw arrays.

- `report.json` — authoritative closing receipt; SHA256 `13752645be96dac7eb334517f9152b7cf63dd56f4cbfc340f4c66288c8c36d52`.
- `report.evidence.json` — nine complete results, gate matrix, artifacts and source/resource provenance; SHA256 `56af531889e7bae0d965bc021ddc382b5993be19e720677eee3c552c3a6e6773`.
- `report.summary.txt` — brief execution/admission outcome; SHA256 `e6a9ca66d438d501c07207dbd627eca1a10a5adbcca2eced6344f2140127ed0d`.
- `verification.json` — independent post-run verification; SHA256 `d8b2bc022449ef4e8e145fefa38815512a4537c7f9211c1a6b1f1693bc92295f`.
- `report.artifacts/` —72 full epoch checkpoints,nine result files,three input manifests,compiled kernel,source review receipt and staged study report.
- `report.invocation.json` and `/tmp/slt-periodic-motion-v3-pilot.lock` — retained single-invocation claims.

Approved spec: `docs/superpowers/specs/2026-11-01-periodic-motion-learning-v3-design.md`. Plan: `docs/superpowers/plans/2026-11-01-periodic-motion-learning-v3.md`. Host instructions: `tools/periodic_motion_learning/README.md`.

## Training-only motion head fitting diagnostic — 2026-11-02

The approved **single six-fit Mac diagnostic completed with valid evidence**. Source `62c4bc9d5e20c7e42d35fa235a72cb116f08c0be`. It used only the fresh seed241 training reference lattice; no held-out panel, parameter sweep, second diagnostic, app/device operation or model expansion ran. `accepted=true` means valid complete execution/export; **deviceAdmitted=false**, as required for this entire recipe.

The original eight-epoch schedule underfitted the training CE relative to the reference. Stronger fitting improved training counts, but **none of the three arms reached the registered training-fit witness** (244/256 and every class at least60/64). Fly and shuffled reached the numerical convex-gap tolerance within the explicit Frobenius norm8 head class; direct hit its8,192-step cap. This narrows the evidence beyond nonzero activity, without establishing a unique cause or absence of motion information.

### Fixed conditions and actual execution

Protected560-cell graph v1, unsigned incoming-normalized wiring, artificial L1/L2/L3 sampling, drive2,decay0.8,threshold1,reset,recurrence0.9 and unit-normalized summary features remained unchanged. Head dimensions remained100/404 parameters for fly/shuffled and111/448 for direct. Both fits consumed identical saved Float64LE feature bytes and started from identical original weights. Only training seed241/reference was constructed, with the complete64-phase ×4-label lattice. All18 fixed-frame hash checks were exactly balanced. No validation/test data was constructed or scored.

There were **768 actual feature encodings**, **6,144 baseline SGD sample updates**, and **10,677 reference batch steps**. Reference full-gradient evaluations numbered10,680 (initialization included), baseline full-gradient evaluations27, and production fixed-head score evaluations9. Reference gradient evaluations covered2,734,080 training example evaluations; scoring and baseline updates are separate counts. The reference used step1,norm8 including biases,8,192-step cap and numerical gap tolerance1e-4, with no adjustment or retry.

### Measured paired fits

All correct counts are training scores out of256. Final means the prescribed eighth baseline epoch or reference convergence/cap point; no alternative checkpoint was selected.

| Arm | Original correct | Eight-epoch correct | Reference correct | Original / baseline / reference fixed-head CE | Reference steps | Numerical gap | Termination |
|---|---:|---:|---:|---|---:|---:|---|
| fly | 64 | 75 | 110 | 1.38615625812 / 1.37529154068 / 1.29870002711 | 1640 | 9.97921495305e-05 | gap-tolerance |
| shuffled | 64 | 102 | 144 | 1.3865603006 / 1.35244407375 / 1.2055294912 | 845 | 9.94915297966e-05 | gap-tolerance |
| direct | 78 | 57 | 105 | 1.38635430801 / 1.38640443983 / 1.37452023399 | 8192 | 0.000374753037059 | iteration-cap |

| Arm | Baseline class correct | Reference class correct | Baseline norm | Reference norm | Reference gradient norm | Projected steps | Derived numerical CE lower bound |
|---|---|---|---:|---:|---:|---:|---:|
| fly | 34,1,2,38 | 26,31,30,23 | 0.739294561526 | 7.99999999999 | 0.00737943856641 | 782 | 1.29860023496 |
| shuffled | 45,9,4,44 | 42,29,38,35 | 1.21211630001 | 7.99999999999 | 0.016341840447 | 471 | 1.20542999967 |
| direct | 14,0,0,43 | 32,32,19,22 | 0.26028289362 | 7.99999999999 | 0.000852110053214 | 1516 | 1.37414548095 |

Class order is right,left,down,up; each has64 training clips. All baseline final heads were within norm8 and agreed with unclipped CE, so all objective comparisons were available. Every final reference head was on the prescribed inner projection radius8*(1-2^-40). This active norm budget materially limits interpretation.

Fly improved75→110 correct (29.30%→42.97%), shuffled102→144 (39.84%→56.25%), direct57→105 (22.27%→41.02%). The registered strong optimization witness is false for every arm because no reference achieved the training-fit criterion. These measured improvements show better CE-fitting weights exist, but do not explain away the previous held-out failures.

For fly/shuffled the numerical gaps were below1e-4, placing their final CE near the minimum **within norm8**, subject to ordinary Float64 verification. This is not a certificate of maximum possible accuracy, all unbounded affine heads, nonlinear decodability or generalization. CE minimization can trade classification accuracy. Direct did not reach the registered convergence threshold; its result remains `reference-cap-inconclusive`, even though its numerical bound is reported. No larger radius,extra steps,new loss or different classifier followed.

### Representation and signal checks

| Arm | Exact constant / zero coordinates | Distinct feature rows | Collision-based correct ceiling | Nonzero clips | Raw mean variance | Noninput spike fraction | Output spikes |
|---|---|---:|---:|---:|---:|---:|---:|
| fly | 50 / 50 | 256 | 256 | 256 | 0.00302083102438 | 0.0244070542564 | 0 |
| shuffled | 38 / 38 | 256 | 256 | 256 | 0.0123489569782 | 0.0115616686773 | 761 |
| direct | 0 / 0 | 256 | 256 | 256 | 2.5865119324e-05 | 0 | 0 |

All256 normalized rows were distinct in each arm, so there is **no exact-collision restriction below256/256**. This does not establish linear separability or held-out recognition. Near-equal vectors were not grouped. Fly training again had zero spikes in all50 outputs; its first50 rate coordinates were zero and its remaining passive final voltages were active. Shuffled produced761 output spikes and38 zero coordinates. Direct has no recurrent neuron activity. Raw/normalized moments,class centroids/within-class variance,full population/type counters and all feature bytes are retained.

### Runtime, verification and preservation

The study process took **3.5656825 seconds**, with peak sampled RSS **34.203125 MiB**. Total compilation/run/independent verification/export through closing publication was **22.153245 seconds**, below600s. The closing receipt records22.152591 seconds before its final commit. Compiler/Python memory was not sampled; these are Mac CPU measurements, with no GPU,energy or iPad measurement. Start:2026-11-02T04:55:19.610794Z (10:25:19.611 IST).

The independent verifier accepted **211 referenced artifacts**: one input manifest,three feature matrices,three feature metadata files,24 baseline full states,six fit results,87 reference full states and87 history segments. It reconstructed original heads/orders,checked actual feature identities,normalized moments/representation ceilings,training scores/gradients/gaps at every retained full state,full epoch/segmented histories,counters,outcomes and always-false device admission. No new circuit execution,fit or held-out evaluation occurred during verification; it recomputed saved training arithmetic.

New checks passed: **16 Swift fixture groups and12 Python tests**. The full synthetic controller/export fixture crossed128-step checkpoints and was accepted only in explicit synthetic verification mode; production verification rejects its flag. Mutation tests rejected missing/duplicate fits,mismatched features,forged witness/device flags and a rehashed checkpoint with a wrong feature binding. Other tests cover independent finite differences,known radius8 one-hot optimum,identical-feature negative,near-collinear cap behavior,original-SGD parity,raw byte roundtrips,resource/path/no-overwrite boundaries,signal/group cleanup and failed/late/archival-ENOSPC finalization. Unchanged V3 Swift21/Python10,audit Swift8/Python11,and calibration Swift fixtures/Python3 also passed, without rerunning old scientific protocols.

One fresh whole-host source review found one Important end-to-end coverage gap, repaired in one RED/GREEN pass before the diagnostic. No Critical finding remained. **Deferred Minor:** a separate `lowerBound` field is absent from primary evaluation/history JSON. Its value is reconstructable as max(0,CE-numericalGap); this record and `derived-ce-bounds.json` explicitly retain the numerical bounds, including every reference scalar step. This reporting omission does not invalidate the stored objective/gap values. Ordinary Float64 evidence is not a formal interval proof.

Before/after inventories confirm all **95 available protected prior files /12,152,089 bytes** have unchanged content hashes, including V3 reports/checkpoints and its one-shot lock. Inventory SHA256 before and after: `eaa5526191eafd8cc30286d1aeeef0fd28330441c93dabdb577efab430a67f75`. Older audit/calibration raw roots were unavailable and were explicitly marked unavailable; their historical raw bytes were not recreated or reverified. Product,V3,audit and calibration sources were unchanged. No app datasets/checkpoints or device containers were accessed.

### Scope rulings and remaining boundary

- Runtime and fitting claims come only from this one measured diagnostic, rather than source review alone. A good source review cannot establish actual convergence or speed.

- Conclusions cover one development training panel and the bounded affine CE objective. Held-out recognition,biological interpretation,device suitability and robustness remain unmeasured.

- No app build/install/query or device-preservation test was performed; current app/device health and byte state have no new measurement.

- Prior scientific results were hash-protected where available,not rerun or reassessed. Unavailable older raw files remain unauditable.

The immediate evidence supports investigating decoder capacity or temporal readout on the same small circuit under a separately fixed design. It does not select a unique cause or authorize a new trial. No repeated diagnostic,tuning,held-out scoring,graph/bilateral/sign expansion,publication or iPad work followed. Manual controls and existing on-device experiments were not touched.

### Artifacts

Raw files are under `/tmp/slt-motion-head-fit-v1-20261102/` and may later be cleared. Durable measured summaries and hashes are recorded here.

- `report.json` — authoritative completion receipt; SHA256 `19c86473ac9260a54b1c77a8b2e23473ad5fa9e24f76694373a81c1fa9aa800f`.
- `report.evidence.json` — complete paired fits,scalar histories,outcomes,artifacts and provenance; SHA256 `cf5d4a0114b14762b6576f62ee75c4fa98d5c6bedba6831056f472180e1302ed`.
- `report.summary.txt` — execution summary; SHA256 `9b5b7a2e9f881d5fb12ee0c3068e7202579579404951e12eec829d59f63da73b`.
- `verification.json` — independent verification; SHA256 `10d6f9bd1314db0e7d78fe8ea02ada6c9cf82e608f5d370b2e3e6ef1e2eea804`.
- `derived-ce-bounds.json` — derived numerical bounds for every reference step; SHA256 `ee05cfff94e1fed6d54b37268372fe7bedd4a01660ad499ff79ea1773153b62b`.
- `report.artifacts/` — all211 referenced artifacts plus binary,review receipt,protected inventories and staged report.
- `report.invocation.json` and `/tmp/slt-motion-head-fit-v1.lock` — retained one-shot claims.

Approved spec: `docs/superpowers/specs/2026-11-02-motion-head-fit-design.md`. Plan: `docs/superpowers/plans/2026-11-02-motion-head-fit.md`. Tool: `tools/motion_head_fit/README.md`.
