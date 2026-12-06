# MaleCNS frozen spiking-reservoir benchmark

This is an experimental third model comparison alongside Transformer and
BiLSTM v2. It loads a genuine, bounded wiring subgraph from the
[MaleCNS v1.0 release](https://male-cns.janelia.org/download/), associated with
[Google Research's connectomics collaboration](https://research.google/blog/a-connectomics-milestone-mapping-the-complete-male-fruit-fly-brain/).
The release provides connections, not pretrained sign-language parameters.
No sign-recognition result has been established for this experiment yet.

## What is loaded

The app bundles a 404,860-byte derived JSON containing 512 neurons, 16,722
directed weighted edges and a mandatory shuffled control on the same neurons.
These are a small induced subgraph, not the full CNS or a biological emulator.
It selects the highest synapse-strength curated neurons without using INCLUDE
labels. The [offline importer](../../tools/connectome/README.md) records exact
selection and reproducibility commands. Raw downloads remain outside the repo.

Pinned raw source SHA256:

| File | SHA256 |
| --- | --- |
| body-annotations-male-cns-v1.0-minconf-0.5.feather | `2177e246113e4cfbf1e7772ec37c6da1955ff22e8063d0b1f833101f99a9a3b2` |
| connectome-weights-male-cns-v1.0-minconf-0.5.feather | `e35da783d1c686b2b58b3b87cd6a403ae43bfcfba8bff28e08ef752c1a56afc1` |

The complete generation-pinned URLs are included in the asset. Source graph
SHA256 is `05762b022fc7d630b8998564d0a5762b421739b8a1aa7f73110bcd2c0935ef5b`;
control SHA256 is `6e53ab85d134ac91f3ece126cb39b98267c12a7e5fac56756cccdc28a8290cae`.
Swift checks graph hashes, dimensions, unique edges, degrees and outgoing weight
multisets before any GPU allocation. The control has 167,220 successful swaps
and retains 2,003 original ordered pairs. It preserves directed degree and
outgoing synapse-weight multisets, but not incoming weighted strengths.

MaleCNS v1.0 attribution: HHMI Janelia FlyEM, University of Cambridge,
MRC Laboratory of Molecular Biology and Google Research,
[CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). This work modifies the
data through selection, normalization and shuffling; no endorsement is implied.

## Model and learning

Use the same shared non-augmented pose transform as production testing:
whole-clip resampling to 60 frames, per-frame centering, 180 values/frame
(x, y, confidence for 60 landmarks). A deterministic sparse adapter maps these
180 inputs into 512 units: eight distinct signed inputs per neuron, magnitude
`1/sqrt(8)`, SplitMix64 seed 71817. This mapping is identical in both arms.

For source `i` and target `j`, `W[i,j] = synapses[i,j] / sum_i synapses[i,j]`.
Zero-input columns remain zero. Both graphs are normalized independently by
incoming weight. All weights are positive: neurotransmitter identities,
inhibition, physiological delays and cell-specific dynamics are not inferred.
This limits biological interpretation.

At each frame, with local state reset to zero for each clip:

```text
voltage = 0.8 * previous_voltage + 0.6 * (pose @ input_weights)
          + 0.7 * (previous_spikes @ W)
spikes = voltage >= 1.0
voltage = voltage * (1 - spikes)
features = concatenate(mean(spikes), mean(post-reset voltage))  # 1024 values
embedding = L2_normalize(linear(features))                    # 384 values
```

Reservoir/input arrays are frozen outside the optimizer parameter tree. Only
the 1024→384 linear readout, including bias, learns: **393,600 parameters**.
Both heads start with identical deterministic weights (seed 91919). Frozen
features are encoded once and cached in host memory for both arms. This is a
fixed LIF reservoir with a trained readout, not end-to-end surrogate-gradient
SNN training. A positive result would not prove the fly has learned signs.

## Run and interpret

1. Stop normal training, open Training → Test → “Fly connectome and
   shuffled-control benchmark”. No production checkpoint needs to be selected.
2. Select 1–50 readout epochs per arm (default 10), then “Run both graph arms”.
   Keep the app foreground and awake. Stop cooperatively cancels after the
   current operation; backgrounding cancels too. Normal training and checkpoint
   loading are blocked while this experiment owns the compute reservation.
3. Both arms use the same clip snapshots, feature bytes, word vectors,
   readout initialization, seeded batch order (77777), batch size 8, Adam LR
   0.0001 and existing InfoNCE temperature 0.1 / training smoothing 0.1.
   Stored train, validation and test splits are mandatory; none are created or
   changed. Missing/invalid files are skipped identically in both arms.
4. Only train rows update the head. End-of-epoch validation loss is unsmoothed;
   it selects the best head independently for each arm. The selected head is
   checksummed, strictly reloaded, then evaluated on saved test rows.
5. Read test top-1/top-5, macro-F1, counts, skips, activity, parameter counts and
   encoding/fit/test times for both arms. Candidate recognition uses all stored
   word vectors, not just labels in the current test batch. Macro-F1 averages
   all candidate classes; classes with no support or predictions contribute
   zero. Report its convention when comparing to other implementations.

Artifacts live under `Documents/Experiments/FlyReservoir/<UUID>/`: separate
`connectome/` and `shuffled/` readout safetensors plus provenance JSON, then a
paired `report.json` only after successful completion. Cancelled/failed runs
retain `INCOMPLETE.txt` and must not be ranked. Report JSON includes graph,
input-content and ordered split fingerprints, full candidate words and exact
usable test IDs. Production training history/checkpoints are untouched.

Cached test timing excludes frozen encoding; compare end-to-end latency only
after including pose preprocessing and reservoir encoding on the same device.
Sequential arms can experience different thermals; a single run/seed and this
hub-biased subset cannot establish general superiority. First compare the
connectome arm with its shuffled control. Then compare Transformer/BiLSTM on
the exact same usable test IDs, candidate vocabulary and preprocessing. Do not
rank unmatched denominators or contrastive loss values from different batch
sizes/objectives. Repeat runs/control seeds and uncertainty analysis would be
needed for a research claim. No expected accuracy is hardcoded in the app.

## Verification

Importer tests check deterministic degree/weight-preserving swaps and canonical
fingerprints. `FlyReservoirTests` checks the bundled source/control, rejection
of corruption, metrics, existing-split requirements, training exclusion, and
physical-GPU determinism, reset, active dynamics, readout-only learning,
strict restore, paired artifacts and cancellation. GPU fixtures are synthetic
and are not evidence of INCLUDE accuracy. See [status](../status.md) for actual
build/test/device outcomes and known unrelated failures.
