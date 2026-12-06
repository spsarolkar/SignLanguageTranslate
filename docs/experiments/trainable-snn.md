# Trainable SNN embedding experiment, version 1

Training → Test → **Trainable SNN: train and compare three models** opens
a separate foreground experiment. **Train and evaluate all three SNNs** starts
real on-device gradient training, validation selection and held-out evaluation.
No user-data run starts automatically. The previous
[frozen-reservoir experiment](fly-reservoir.md) and all production models remain
available with their original loaders and artifacts.

## Models

All models accept the existing whole-clip `60 × 180` pose sequence and return an
L2-normalized 384-value embedding. Input is shared non-augmented pose preprocessing
(x/y/confidence, centered per frame, resampled across the complete video).

| Arm | Trainable components | Topology |
| --- | --- | --- |
| MaleCNS | input projection, one strength per existing edge, embedding head | verified 512-node/16,722-edge derived MaleCNS graph |
| Shuffled | same components, seeds and dimensions | existing degree-matched control on those 512 nodes |
| Conventional | input projection, second feedforward projection, embedding head | two 128-unit LIF layers with temporal membrane state |

The conventional arm is deliberately smaller and is not parameter matched. Actual
parameter counts are computed from the optimizer tree and shown with its results.
The fly controls share input seed 71817, readout seed 91919, and batch permutation
seed 77777. The conventional second projection uses seed 99221. All initialization
uses the local deterministic generator; it does not advance MLX global randomness.

Fly recurrent weights are an edge-vector parameter. Immutable unique edge indices
scatter the vector into a dense matrix with exact zeros at absent edges. Backward
gradients gather only the real edges, avoiding a shared dummy index for all absent
connections. The equation, parameter names and checkpoint contract are unchanged.
There is no
trainable dense matrix hiding connections outside the source topology. Synapse
counts initialize relative incoming strengths; learned strengths may change sign.
These signs are task parameters, not measured neurotransmitter identities. The
current subset/dynamics do not reproduce a complete fly nervous system.

## Spiking and gradients

For each frame (all state reset per clip), the graph models use:

```text
W = expand_existing_edges(tanh(edge_parameters))
W = W / max(column_sum(abs(W)), 1)
u = clip(0.8 * previous_membrane + 0.6 * input_projection(pose)
         + 0.7 * previous_spikes @ W, -5, 5)
hard_spikes = (u >= 1)
soft = sigmoid(4 * (u - 1))
spikes = stop_gradient(hard_spikes - soft) + soft
membrane = u * (1 - stop_gradient(spikes))
pooled = 0.5 * concat(mean(spikes) + final_spikes,
                      mean(post_reset_membrane) + final_membrane)
embedding = normalize(head(pooled))
```

Thus spikes are hard in the forward computation, with the sigmoid derivative
used only for learning. Full-sequence surrogate-gradient BPTT learns the input,
existing recurrent strengths and output head together. The conventional arm
applies the same LIF rule to its two stages, feeding first-layer spikes into the
second projection; it pools the second layer. It has membrane memory but no
recurrent synaptic matrix. This follows the general
[surrogate-gradient approach](https://arxiv.org/abs/1901.09948), not biological
plasticity or a claim of preserving evolved behavior.

## Controlled training and evaluation

- Snapshot the selected dataset's stored word embeddings and existing
  train/validation/test assignments. No repartitioning or metadata updates.
- Preprocess once into a host pose cache capped at 512 MiB. Unreadable, empty or
  invalid feature files are skipped identically for all arms. A cache overflow
  fails explicitly instead of silently truncating data. Trainable hidden states
  are recomputed on every forward; frozen reservoir features are never reused.
- Fixed initial settings: Adam LR 0.0001, batch 8, InfoNCE temperature 0.1,
  training label smoothing 0.1, global gradient norm clipping at 1. Choose 1–50
  epochs per arm, default 10. Non-finite loss/gradient/evaluation aborts the run.
- Only training rows update weights. Full epoch-end validation uses unsmoothed
  contrastive loss. Save the best validation checkpoint for each model, strictly
  reload it, then evaluate the untouched test rows against every candidate word.
  Top-1/top-5 use cosine matching; macro-F1 averages the entire candidate vocabulary,
  including zero-support classes as zero. Loss and recognition are separate metrics.
- Epoch history saves train loss, validation scores, elapsed time and thermal
  state. Reports include exact usable sample IDs/splits/word indices, words,
  input/vocabulary and split fingerprints, source/control hashes, configurations,
  selected epochs, counts/skips, actual parameter counts and activity.

## Artifacts and lifecycle

`progress.json` is atomically updated before each training batch and after each
completed optimizer update, with arm, epoch, batch, completed clips, loss, active
MLX bytes and timestamp. It also identifies initialization, validation, checkpoint
save, restore, test and timing phases. This diagnostic file survives a fatal GPU
abort; it is neither a resumable optimizer snapshot nor a completion report.

Outputs live under `Documents/Experiments/TrainableSNN/<UUID>/`, with each arm's
`best.safetensors`, `model.json` and `history.json`. The checkpoint contract is
`trainable-snn-v1`, independently validates configuration/topology/content hashes
and exact parameter keys/shapes, and rejects tampering or other model families.
It is intentionally separate from Transformer/BiLSTM and frozen readout formats.

`INCOMPLETE.txt` remains until all three models have trained, reloaded and tested.
Only then is the paired `report.json` written and the marker removed. Stop and
backgrounding cancel cooperatively after the current operation. A critical device
thermal state aborts at a boundary. These are foreground experiments without silent
audio. Normal training and other experiments share one compute reservation.
Every new run starts fresh; saved best weights are not optimizer-resume snapshots.
Cancelled/failed artifacts can be inspected but must not be ranked as completed
comparisons. No production checkpoints, runs, datasets or splits are modified.

## Efficiency measurements and limits

The implementation uses dense MLX matrix operations every frame. Sparse firing
does not automatically skip these operations, so energy savings on an M1 iPad are
an experimental question. The scientific precedent for task-trained biological
connectivity is [Lappalainen et al.](https://www.nature.com/articles/s41586-024-07939-3),
which studies fly visual processing; it does not establish sign-language accuracy
or iPad efficiency.

Report preprocessing, fit and full test-forward/scoring times separately. Warmed
forward latency is the mean of five synchronized batch-1 forwards of the same
first held-out clip after one warm-up, including host dispatch and embedding
materialization, excluding pose extraction/preprocessing and vocabulary scoring.
It is a small latency sample, not a percentile benchmark across the dataset.

MLX active memory is sampled before each arm and its peak counter is reset before
allocating that model. The reported peak includes any still-live models in the
process and training/restore working state, including original plus reloaded
weights during verification; it is not single-model inference footprint. The
baseline exposes that context. It excludes the host pose cache,
allocator cache and much of whole-app/device memory. Temporary MLX buffer caching
is capped at 128 MiB (or a smaller pre-existing limit), then the old limit is
restored. Device start/end battery/charging and thermal states are contextual;
they do not measure joules or establish an energy-efficiency claim.

Compare the trained fly graph first with its trainable shuffled control. Compare
all architectures at matching test identities/candidates and useful accuracy;
training and inference have different costs. Sequential arms, one initialization,
one control graph, differing model sizes and thermal drift limit conclusions.
Repeated seeds/order controls and measured energy instrumentation are future
research work. No accuracy, wattage or speedup is assumed or hardcoded.

See [plan](../plans/trainable-snn-v1.md) and [status](../status.md) for actual
verification and deployment evidence. GPU toy-learning tests verify gradient
paths, updates and restoration; they are not INCLUDE performance results.
