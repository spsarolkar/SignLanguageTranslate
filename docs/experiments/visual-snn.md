# Visual SNN training

The local implementation is integrated under [the assigned plan](../plans/visual-snn-training.md).
Final Simulator: 750 passed, 38 physical-GPU skips and the two recorded
pre-existing download failures. Final physical iPad run: **76 passed, one
Simulator-only layout skip, zero failures**. The update is installed in place,
launched normally and remained running at the post-launch check. Existing saved
data passed the preservation checks below. No user-data training or benchmark
was started. Accuracy and energy advantages remain unproven.

## Purpose and controls

The experimental Visual SNN uses the same Configuration, Metrics,
Model, Logs, History and Test screens as Transformer and BiLSTM. One model runs
at a time. Its topology choices are the biological patch, its shuffled control
and a conventional dense recurrent LIF control with the same input/output cells
and readout. The conventional control learns a full recurrent matrix and has a
larger parameter count; it is not parameter matched. The older standalone SNN
and reservoir sheets remain available as historical experiments.

The connectome provides a wiring constraint, not pretrained sign-language
weights or established biological intelligence. The implementation is dense
Metal computation; it has no demonstrated power advantage over the other models.

## Reproducible extraction

`tools/connectome/prepare_visual_patch.py` consumes the two pinned, cached
MaleCNS v1.0 Feather files. It verifies their source fingerprints and needs only
the previously approved temporary Mac-only PyArrow/NumPy environment. Do not
add them to the iPad app or commit the raw graph or virtual environment.

The initial engineering candidate is a right visual-motion motif: axial centre
(18,20), core radius 1 and support halo 2, using distance
`max(abs(dq), abs(dr), abs(dq-dr))`. Column labels for lamina/support cells come
from assignedOlHex. Tm3, T4 and T5 membership uses the column of their strongest
L1, Mi1 and Tm9 presynaptic cell respectively, breaking equal-weight ties by
smaller source body ID. These are recorded column proxies, not measured neuron
positions. Cell soma side alone is insufficient: CT1 and unpositioned TmY15
support cells are selected by their actual connections to retained output cells,
including a contralateral CT1 soma. No cell is assigned a fake column.

Measured artifact:

| Quantity | Count |
| --- | ---: |
| Traced selected cells | 560 |
| L1/L2/L3 input cells | 111 |
| T4/T5 output cells | 50 |
| Directed internal pairs, excluding self | 9,464 |
| Retained internal synapse-count sum | 91,042 |
| External incoming synapse-count sum | 198,392 |
| External outgoing synapse-count sum | 788,563 |
| Retained input weight at T4/T5 outputs | 9,854 |
| Omitted input weight at T4/T5 outputs | 4,124 |

The output population therefore retains approximately 70.5% of its incoming
synapse-count weight. Boundary counts include excluded/untyped source segments,
not just curated neurons. Photoreceptor inputs are replaced by the task encoder.
L5 is retained (37 cells), but this is an incomplete ablation, not a closed
visual system. CT1's whole-field arbor is approximated by one point LIF unit;
its compartmental computation is not reproduced. The 560-cell result is a
bounded starting configuration, not the smallest scientifically valid circuit.

The shuffled graph preserves neuron IDs, input/output mapping, in/out degree
and each source's outgoing weight multiset. It destroys spatial and type-specific
wiring and does not preserve each destination's total synapse weight. Both
original/control require input-to-output reachability. Exact body IDs, selection
methods, source URLs/hashes, graph hashes, licensing and limitations ship in the
280,224-byte JSON artifact. The loader also pins the entire artifact SHA-256.

## Input and computation

The shared preprocessor emits `[B,60,180]`: 60 body/hand landmarks, each with
neck-centred x/y/confidence. Confidence is not a depth coordinate. Three spatial
Gaussian maps distinguish body, left hand and right hand, weighting by confidence;
zero-confidence landmarks emit no heatmap signal. Positive/negative frame
differences provide ON/OFF channels, yielding nine channels per input cell. The
first frame compares against a zero map. Sigma is 0.18 in centred pose units.

The chosen hex-to-pose transform maps q rightwards and r with a hexagonal skew
upwards; its scale is `(core radius + 1)`. This is a task coordinate convention,
not a measured calibration between fly retinal columns and human visual fields.
A learned shared nine-channel adapter drives only recorded L1/L2/L3 input cells.

Each frame updates point-neuron LIF state:

```
v = clip(0.8 * membrane + inputDrive + 0.7 * spikes @ W, -5, 5)
spikes = hard(v >= 1)       # sigmoid surrogate derivative, slope 4
membrane = v * (1 - stopGradient(spikes))
```

Existing-edge strengths are task trained and may change sign; neurotransmitter
and receptor physiology are not imposed. Incoming absolute recurrent strength
is bounded. The dense conventional control uses the same bound on a learned
full recurrent matrix. State resets for each independent sequence.

The readout combines mean and terminal spike/membrane activity at the 50 T4/T5
outputs. A parallel 360→32 tanh branch consumes mean and final raw pose to retain
static handshape/body-position information. A learned head maps the concatenated
132 values to a normalized 384-value embedding. This hybrid can learn from its
static branch; biological-topology benefits must be established by the controls.

## Safety, persistence and fair evaluation

Embedding objectives only; unsupported cross-entropy settings are rejected.
Batch size is bounded to 1–8. Geometric/temporal augmentation is disabled for
this first visual comparison version; unseeded augmentations would break matched
inputs across independently launched graph arms. Visual/control arms sort sample IDs before a
seeded per-epoch shuffle, so batch membership is independent of SwiftData fetch
order. Asynchronous loading may permute rows within a batch; paired targets stay
aligned and these models have no dropout. Existing model shuffle is unchanged. Shared trainer losses/callbacks/validation semantics
remain in use; the visual step uses one forward pass and norm clipping. The
shared single worker and thermal/manual pause rules own training. Keep-awake
uses explicit claims so a finishing experiment cannot enable sleep during a
remaining active claim. This does not permit arbitrary background GPU training
or prevent a user from manually locking the iPad.

A `visual-snn-v1` checkpoint records the exact graph, heatmap, dynamics, readout
and candidate-word contracts. Loading verifies family, version, artifact hash,
weight digest and all parameter keys/shapes. A failed load does not leave an
older model available for testing. Disk continuation creates a child run with a
fresh optimizer at the next epoch; source files are preserved. Live Pause/Resume
retains the same worker and optimizer. Exact mid-epoch disk recovery is not
implemented.

Visual runs require non-empty saved train/validation/test partitions. Future
runs record a comparison identity of selected sample IDs, actual partitions,
feature-file fingerprints, target fingerprints, vocabulary and shared
preprocessing contract. Old runs lacking evidence are not presumed comparable.
The Test screen saves per-checkpoint top-1/top-5/macro-F1 reports with forward
and preprocessing timing, excluding the first clip from forward timing. History
retains training wall duration, including pauses. Rankings also require the same
actually evaluated test IDs and usable inputs;
skipped clips cannot silently change the denominator between models.

Do not start training or benchmarks automatically. Before physical checks or an
update, confirm no active training/extraction and back up checkpoints/artifacts.
Short toy/GPU tests prove implementation properties, not INCLUDE accuracy,
overnight reliability, physiological fidelity or energy savings.

## Additional epochs after a saved run — 2026-10-24

The deployed continuation repair replaces the ineffective Add 10 alert with an
explicit Additional epochs control and a metadata-derived range. The budget is
anchored to the checkpoint's actual epoch, not later unsaved metrics or the
source configuration's old maximum. Checkpoint 50 + 10 means epochs 51–60;
checkpoint 49 + 10 means epochs 50–59. This is an upper budget: existing early
stopping and manual/thermal controls can end or pause work earlier.

Continuation preserves the source config/checkpoints and starts a child run with
the saved settings plus the new absolute epoch limit. Optimizer state, scheduler
state and old chart history are not restored. The new child gets fresh optimizer,
callback state and metrics, as before. Hugging Face checkpoint backup remains a
separate future task.

Pure/metadata checks cover both boundary examples, invalid/overflow budgets,
source-settings preservation and failure before model preparation. The physical
fixture completed 50 tiny synthetic epochs, restored its best checkpoint at 49
and executed every epoch 50–59 in a new child run: ten additional epochs. Parent
configuration and all source-file hashes were unchanged. Early stopping was
disabled only in the fixture to test the complete budget. Final iPad suite:
84 passed, two layout-only skips, zero failures. Final Simulator: 759 passed,
38 GPU skips and the two known download failures; focused 45 passed, five skips.
Both builds and codesign checks pass; counter renders at 360/760 points were
inspected. Functional checks do not establish real-data accuracy or convergence.

The user confirmed idle and unlocked the iPad again for the checks/update.
Installation and normal launch succeed; the process remained running at the
post-launch check. All 39 checkpoint and 32 experiment files match pre-test
hashes. Six logical tables match, including nine saved runs; all 8,586 dataset/
download file size/mtime entries match. TrainingState.json remains absent;
large payloads were not rehashed. No training on user data was started. Evidence:
`/tmp/slt-continuation-ipad-20261024.xcresult`,
`/tmp/slt-continuation-ipad-diagnostics-20261024/` and
`/tmp/slt-continuation-preservation-result-20261024.json`.

## Stateful continuation checkpoints — 2026-10-25

The deployed implementation saves a complete epoch-boundary training state.
Device verification and installation are complete after reconnection, a pairing
refresh, and fresh user-data backups. For new checkpoints, leave the LR override off and keep the
saved threshold to restore Adam moments/effective LR and scheduler position.
The preview distinguishes full state from older weights-only saves and shows
the saved effective LR separately from the original configured rate.

A completed-epoch snapshot is committed AFTER callbacks, including an LR
reduction. It contains model weights, Adam first/second moments and update count,
plateau best/wait/cooldown or cosine phase/horizon, early-stop/best counters,
model specification and comparison provenance. Latest continuation snapshots
are separate from best-validation weights used by Test. The latest complete
epoch can therefore differ from the best-loss epoch. Charts stay per child.

On disk, a run has ResumeState/latest.json pointing to one immutable UUID
folder containing model.safetensors, model_metadata.json, optimizer.safetensors,
training-state.json and supporting model/provenance JSON. The pointer is published
only after all files are written. Two generations are retained; interrupted
uncommitted writes preserve the previous pointer, and incompatible/corrupt
committed state is rejected without silently downgrading to weights-only.
Source runs and old best-weight files are not rewritten.

Explicit LR tuning retains moments but resets plateau wait/cooldown, or starts
a fresh cosine segment over the added epoch budget without warmup. Changing
only the plateau threshold also resets wait/cooldown while retaining best.
Without tuning, cosine keeps the saved original horizon and remains at its floor
beyond it. Early stopping still applies with saved counters; it can end a new
budget early. Optimizer-state continuity is not a guarantee of improving loss.

Old checkpoints cannot recover moments/counters that were never saved. Their
first continuation explicitly restarts those components; the first new completed
epoch then creates a full snapshot. Raw interrupted-session markers and partial
epochs are not recoverable checkpoints. RNG, random data order and augmentation
state are not persisted, so bitwise stochastic replay is outside scope. Bundles
are local; cloud synchronization remains unchanged and does not establish a
full-state backup on Hugging Face.

The adapter matches pinned MLX Swift 0.30.6 Adam (which omits bias correction)
in the physical parity check. Deterministic split/uninterrupted updates match
within 1e-6 for parameters and exactly for restored moment arrays. Simulator:
focused 68 passed/eight GPU skips; final full 782 passed/41 skips with the same
two known download failures; state/control subset ten passed/three GPU skips.
Signed build/codesign pass. Physical suite: 110 passed/two layout-only skips,
zero failures. Atomic generation/retention, corruption/config rejection and
full SNN restore/Test checks pass. The synthetic source saved epoch 50/Adam
step 50 at LR 1e-5, the explicit-tuning child restored moments at 5e-5 and saved
60/step 60, and the untuned child restored that state and saved 70/step 70 at
next LR 5e-6. These are functional checks, not a convergence/energy benchmark.

In-place install and normal launch succeed; the process remained running at the
later check. All 85 checkpoint/32 experiment files match backup hashes, six
logical tables match (18 runs/4,257 feature records), as do 8,586 dataset/download
file size/mtime entries. TrainingState.json remains absent; large payload bytes
were not rehashed. Latest older source: saved best epoch 107/loss 1.4540846,
although its run completed epoch 110. It remains weights-only for its first
recovery; new complete epochs then include state. No user-data training started.
Evidence: /tmp/slt-state-deploy-ipad-20261025.xcresult,
/tmp/slt-state-deploy-ipad-diagnostics-20261025/ and
/tmp/slt-state-deploy-preservation-result-20261025.json.

## Selecting the next continuation source — 2026-10-24

Saved iPad logs confirmed a UI defect: after training epochs 61–70 from an
epoch-60 source, the Run to Resume picker retained that parent. Pressing Continue
again deliberately loaded the selected epoch-60 weights, repeating 61–70 rather
than advancing to the child. The model was not randomly reinitialized. An
improved child checkpoint at epoch 69/loss 1.4930894 remains intact and has been
backed up with matching weight/metadata SHA256. Its run is
`Resume 6:24 PM A45AEF25`; another completed child has loss 1.4946512 at 69.
Current runs still use 1e-4 unless the optional override is enabled.

The deployed repair selects the most recent completed run on a newly opened idle
dashboard and advances to the completed child after each run. Older sources
remain selectable for intentional branches. Source name, saved best epoch and
saved loss are visible before Resume. New child logs no longer copy earlier
attempts. This continues the selected run's saved best weights, which may be
earlier than the final epoch; it does not restore optimizer/scheduler state.
A fresh Adam state can still cause transient changes even with the right weights.

Focused Simulator 59 passed/five GPU skips; full 773 passed/38 skips with the
two known download failures. Signed build/codesign pass. After idle confirmation,
the physical suite passed 98 checks with two layout-only skips and zero failures.
The synthetic source completed 50 epochs; children ran 51–60 then 61–70, using
the completed child's saved checkpoint on the second continuation. Both source
configs/files stayed unchanged, the configured child LR remained 5e-5 and logs
were isolated to each child. This is a functional chain test, not evidence that
fresh optimizer state is equivalent to uninterrupted training.

The user's latest run had completed by deployment, saving epoch 70 with loss
1.4828148 in `Resume 8:58 PM FCA24DDE`; its weights match their metadata hash.
Select that run for a 71–80 continuation. The optional LR override is still
explicit: enable it to start at a lower configured LR than the source's 1e-4.

In-place installation and normal launch succeeded; the process remained running
at the later check. All 65 checkpoint and 32 experiment files match pre-test
hashes; six logical tables match (14 saved runs, 4,257 feature records), as do
8,586 dataset/download file size/mtime entries. TrainingState.json remains absent;
large payload bytes were not rehashed. No training on user data was started.
Evidence: /tmp/slt-chain-install-ipad-20261024.xcresult,
/tmp/slt-chain-install-ipad-diagnostics-20261024/ and
/tmp/slt-chain-install-preservation-result-20261024.json.

## Lower learning rate for a continuation — 2026-10-24

Under Configuration, select the saved run, set Additional epochs, enable
Override learning rate, and choose the new rate before resuming. For a source
configured at `1e-4`, `5e-5` is an available first lower-rate trial; it is not a
measured optimum. The override defaults off. Both the saved configured rate and
the new child rate are shown. The child Adam instance uses the chosen rate;
the parent's settings, weights and earlier metrics remain unchanged. Optimizer
and scheduler state restart, so the saved configured rate may differ from the
last effective rate used by the parent. Existing early stopping still applies.

Reduce on Plateau now uses a configurable relative significance threshold,
defaulting to 1%, including when older configuration JSON has no threshold.
This intentionally changes the old any-decrease policy for future runs and
continuations without rewriting saved artifacts. A loss improvement must exceed
`max(0.0001, abs(retained best) * threshold)` to reset patience. Tiny gains can
accumulate against the retained significant best. Missing/nonfinite metrics do
not consume patience; cooldown still records significant bests. On expiry of
the configured patience, the LR is multiplied by 0.1 with a `1e-6` floor, and
the optimizer update is awaited before the next epoch. The scheduler never
raises an already lower LR. A 0% relative threshold retains the absolute floor.
The dashboard shows actual optimizer LR, which is also stored as an optional
batch-metric field; old metrics decode with no fabricated historical rate.

A unit replay of the measured epoch-51–60 loss sequence reduces LR at epoch 59
with patience 5 and the 1% threshold. This establishes policy timing, not an
accuracy benefit: the real model has not yet been retrained with this override.
Compare several completed epochs of validation loss/top-1 accuracy with the
same split; lower LR cannot guarantee that this SNN catches the Transformer.

Verification: focused Simulator 59 passed/five GPU skips; full 773 passed/38
GPU skips with only the two known download failures. Final physical suite:
98 passed/two layout-only skips, zero failures. The synthetic source checkpoint
at 50 continued through all epochs 51–60 with actual initial Adam LR `5e-5`;
child settings were persisted and all parent source-file hashes/configuration
matched. The device fixture retains the child ID before normal session cleanup
clears the active ID. Four enabled/disabled narrow/wide renders were inspected.

The update is installed and normally launched, with its process still running
at the later check. All 49 checkpoint and 32 experiment files match pre-test
hashes; six logical tables match (11 saved runs, 4,257 features), along with
8,586 dataset/download file size/mtime entries. TrainingState.json remains absent;
large payloads were not rehashed. No real-data training was started. Evidence:
`/tmp/slt-lr-tuning-ipad-final-20261024.xcresult` and
`/tmp/slt-lr-tuning-preservation-result-20261024.json`.

## Model tab: circuit and learning explanation — 2026-10-23

The shared Model tab now includes a schematic MaleCNS context map highlighting
the source visual-motion motif, followed by a type-level projection of the
actual bundled network. The context map does not claim measured anatomy or a
whole-brain neuron reconstruction; it labels the omitted central brain, other
optic-lobe regions and ventral nerve cord, and discloses contralateral CT1 support.
Links to the full MaleCNS explorer and ON/OFF pathway paper are provided in-app.

The network groups all 560 cells into their 23 recorded types. Tiles distinguish
111 lamina input cells, supporting cells and 50 T4/T5 readout cells. Selecting a
type highlights incoming pairs in blue, outgoing pairs in teal and within-type
recurrence in violet, with exact incoming/outgoing counts. Curves aggregate all
9,464 selected graph-arm directed pairs without inventing neuron positions or
showing simulated live spikes. Shuffled controls use their own rewired pairs;
the conventional control shows all 313,600 recurrent positions, including self
positions, rather than presenting the original fly wiring as its topology.

The forward diagram shows keypoints → nine heatmap/change channels → learned
lamina adapter → 60 LIF steps → T4/T5 spike/voltage readout plus the parallel
32-value static branch → normalized 384-value embedding. The training diagram
separates hard-spike forward simulation from sigmoid-surrogate backpropagation
through time and Adam updates. It identifies trainable adapters/edge strengths/
static branch/readout versus fixed IDs, mappings, masks and dynamics. The loss,
InfoNCE settings and configured Adam learning rate/batch size come from the
selected or saved run configuration; the shown configured LR is not a live
scheduler readout. History uses the verified checkpoint arm, rejecting unsupported
metadata instead of silently showing a different topology.

Verification: projection tests account for every cell, directed pair and source
synapse-count sum, validate per-type incoming/outgoing totals, distinguish dense
controls and check saved topology rejection. Full Simulator: 753 passed, 38 GPU
skips, two pre-existing download failures; final focused checks: 15 passed, five
GPU skips. All three arms were rendered and inspected at 360/760-point widths;
text wrapping was corrected after the first review. Native accessibility labels,
selected traits and a spoken overview were code-inspected; no automated tap or
VoiceOver result is claimed. The signed app builds and passes codesign verification.
No training architecture, weights, checkpoints or sync behavior changed.

The user confirmed idle and authorized installation, then reconnected/unlocked
the iPad. The in-place update launches and remains running at the post-launch
check. All 24 checkpoint and 32 experiment files match their pre-update hashes;
logical records (including six runs) and the 8,586 dataset/download file metadata
entries match. TrainingState.json is absent before/after. Payload videos/features
were not rehashed. Evidence: `/tmp/slt-visual-model-full-20261023.xcresult`,
`/tmp/slt-visual-model-focused-20261023.xcresult` and
`/tmp/slt-visual-model-preservation-result-20261023.json`. No training was started.

## Physical acceptance — 2026-10-22

On the user's M1 iPad Pro 11-inch (3rd generation), iPadOS 27.0.1, the final
isolated suite passed all 76 applicable tests; one architecture-render test is
Simulator-only. This includes Visual SNN gradients and existing-edge updates,
finite normalized embeddings, missing-point handling, independent sequence
state, toy learning and exact checkpoint-output round-trips in all three arms.
The shared trainer fixture passed live Pause/Resume, checkpoint save/load,
held-out evaluation and disk continuation into a child run without changing its
source. Transformer/BiLSTM configuration, restore, inference and lifecycle
regressions also passed. Test data was synthetic and isolated from user samples.

Measured optimizer loop, batch 8 × 60 frames × 180 values, 256 updates per arm:

| Arm | Trainable parameters | Update-loop seconds | Mean ms/update | Peak MLX allocation, bytes |
| --- | ---: | ---: | ---: | ---: |
| Visual patch | 72,098 | 18.535 | 72.40 | 90,979,460 |
| Shuffled patch | 72,098 | 18.591 | 72.62 | 93,289,604 |

The conventional SNN's 376,234 trainable parameters and toy learning/restore
were verified; it did not receive this repeated-update timing run. Timings cover
the forward/loss/backpropagation/Adam loop including synchronization and initial
warm-up, excluding file decoding and shared preprocessing. They are training
update timings, not inference latencies or cross-model speed comparisons. MLX
peak allocation is not total process memory. The cache limit was 32 MiB; peak
MLX allocation and final live-allocation growth stayed below the asserted
512 MiB bounds. Thermal state was nominal before and after each measured arm;
no claim is made about every intermediate instant or an overnight run.

Evidence outside the repository:
`/tmp/slt-visual-ipad-unlocked-final-20261022.xcresult`,
`/tmp/slt-visual-ipad-unlocked-summary-20261022.json` and exported runner output
under `/tmp/slt-visual-ipad-diagnostics-20261022/`.

The user confirmed no training/extraction and unlocked the device before tests.
Before replacement, 18 checkpoint files, 32 experiment files and the SwiftData
store were backed up. After installation and normal launch, all 50 saved
checkpoint/experiment file SHA-256 hashes match exactly. Logical database
fingerprints match for 2 datasets, 4,257 feature records, 4,257 videos, 277 labels,
8,514 label/video relations and 5 training runs. The comparison excludes only
SwiftData's optimistic-lock counter and dataset last-access timestamps. All
8,586 dataset/download file sizes and modification times also match; large video
and feature payloads were not independently rehashed. TrainingState.json was
absent before and after. No fixture runs, feature files or checkpoints remain in
the user's store. Preservation result:
`/tmp/slt-visual-preservation-result-20261022.json`.

The signed bundle passes strict/deep codesign verification and contains the
pinned graph SHA-256. The in-place install and normal launch succeeded; process
2806 was still present at the post-launch check. This is a launch smoke check,
not an overnight stability test. Select Training → Configuration → Model Type
→ Visual SNN, then choose the topology in the shared trainer.

## References and attribution

- [MaleCNS downloads](https://male-cns.janelia.org/download/).
- [ON/OFF motion circuit anatomy](https://elifesciences.org/articles/40025).
- [Complete male visual-system inventory](https://doi.org/10.1038/s41586-025-08746-0).
- [Connectome-constrained visual modelling](https://doi.org/10.1038/s41586-024-07939-3).

MaleCNS v1.0: HHMI Janelia FlyEM, University of Cambridge, MRC LMB and Google
Research; CC BY 4.0. Derived subset and shuffled control; no endorsement.

## Visual-to-central v2 and full 3D atlas (2026-10-26)

v1 remains the original immutable560-cell/9,464-pair/111-input/50-T4-T5-readout
model with threshold1. The additive v2 experiment preserves those cells and
sampling inputs, adds137 traced visual-projection cells and327 traced central
recipients, and reads50 central cells. Its source-induced graph has27,685 directed
pairs. The shuffled arm preserves degrees/outgoing-weight multisets; the dense
control is a separate, larger parameterization. No whole CNS is trained.

Selection is independent of sign labels and test scores: retain the v1 core,
rank direct T4/T5 visual-projection recipients by summed source synapse weight,
retain connected central recipients with numeric-ID ties, then induce source
edges and quantify the cut. Source hashes, exact IDs/roles, edges, boundary counts,
selection audit and matched control are in `malecns-visual-central-v2.json`, SHA256
`603f3e0ac3e76626fb049343d2d59e3c90cfc06a5b0e97da5bebbd93f10e7dbd`.

### Firing calibration and resource evidence

The user approved a v2-only calibration after the initial expanded readout was
silent on the seeded pose fixture. With threshold1, the original T4/T5 cells had
subthreshold voltage but no spikes, so the extra downstream circuit got no spikes.
Threshold0.75 restored T4/T5 spikes but not central spiking. Threshold0.5 restored
central activity (mean0.293208 spikes/cell/frame on this fixture), with mean output
change0.045646 when ablating the circuit, dead-cell fraction0.206055 and no clamp
hits. Threshold0.25 was much more active (central0.905292). The highest passing
threshold,0.5, is pinned for v2; v1 equations/threshold remain unchanged. These
are artificial point-neuron dynamics, not measured fly physiology or frequencies
in Hz. No real held-out test data was used for selection/calibration.

Fresh M1/MLX0.30.6 profile: batch8,60frames, unchanged InfoNCE, seeded synthetic
poses, Adam1e-4,32MiB MLX cache limit,2warm-up+16timed synchronized updates; nominal
thermal state. Approximate results:

| Cells | Median update (s) | p95 (s) | Peak MLX (MiB) |
|---:|---:|---:|---:|
|560 (v1)|0.0753|0.0787|86.3|
|640 (v2)|0.0816|0.0849|135.3|
|768 (v2)|0.0871|0.0921|214.5|
|896 (v2)|0.0957|0.0990|280.0|
|1024 (v2)|0.1037|0.1072|358.5|

The selected1024cell model fits the <=2x median/p95 and <512MiB engineering gate.
Separate32update checks passed for connectome/shuffled/dense controls (90,319 /
90,319 /1,111,210 trainable values); peaks about371.1/365.4/390.7MiB with bounded
allocations. This is not a matched real-data Transformer/BiLSTM accuracy, battery,
or long-duration thermal benchmark. Dense recurrence still computes inactive
matrix positions; event-driven efficiency is not established.

The shared lifecycle physically saved epoch2, restored Adam step2/effective LR
and scheduler state, continued to4, and tested synthetic held-out clips. v2
metadata carries the exact graph JSON, including source/selection/control records,
with a pinned byte hash; wrong family/version/graph/shape/fingerprint fails before
weights apply. Optimizer/scheduler/RNG limitations remain as documented for the
shared trainer. No v1 weights or moments are silently reshaped into v2.

### Using the experiment and explorer

For a new experiment choose **Configuration → Run to Resume → None (Start Fresh)**,
then **Visual SNN → SNN circuit → v2 · Visual → central experiment**. Select the
connectome or matched control and keep the persisted split/vocabulary unchanged.
Continue old v1 runs separately; their graph and threshold are fixed. Additional
neurons and restored firing are hypotheses, not evidence of better sign accuracy.

Model and saved-run Model views show the full published annotation catalogue with
progressive geometry:211,577 bodies, with164,606 traced/classified entries in the
default filter. The coarse CNS context is a measured soma cloud, not an ROI mesh.
The v1 pinned pack has560/560 SWCs (44,449 simplified segments); v2 has1024/1024
(130,875 segments). Missing somata use explicitly labelled skeleton display
anchors. Input encoder q/r and neck-centred heatmap x/y are distinguished from
anatomical XYZ; readouts feed an external learned384-value embedding head.

Orbit/pan/pinch, focus/isolate, ID/type search, selected-cell highlighting and the
accessible list all use exact model identities. Public SWCs load on demand with
bounded requests/cache; per-object hashes and source links identify geometry.
The optional7.22GB full connectivity pack supports anatomical partner inspection
without drawing151million edges. Logical model overlays remain separately labelled;
control wiring is synthetic, not altered anatomy. No live firing animation is
invented. Viewer rendering pauses while idle/offscreen, and active training defers
network/import work. Manual gestures and VoiceOver still require human acceptance.

Physical coexistence check:16 V2 GPU updates with rotating native atlas rendering,
403,553 vertices /12,913,696 buffer bytes, peak MLX382,546,320bytes; no renderer
errors, finite updates and installed-pack lookup validated. This establishes a
bounded integration check, not a universal frame-rate or battery claim.

Delivery recheck (2026-10-27): 48 physical checks passed, five explicit skips,
zero failures. The matched nominal-thermal v1/v2 median update times were
0.0762/0.1038 s and p95 0.0809/0.1079 s; selected v2 peak MLX was363,859,352bytes.
This confirms the engineering gate on the final build; sign accuracy and energy
are still unmeasured for this v2 experiment. Normal installation/launch and
before/after saved-data preservation were verified. See docs/status.md.
