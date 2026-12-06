# Corrected INCLUDE BiLSTM baseline

Train a fresh closed-set classifier on the private Apple Vision release `94e40d1d22ff9df69fe8382812959f0dd8d607e1`. Use a Python 3.12 environment with `requirements.txt`. Download the immutable `metadata/split-v2.json`, `SHA256SUMS.txt`, `schema.json` and `data/apple-vision/*/*.jsonl.gz` under `<experiment-root>/data` using authorized Hugging Face access. The root and its artifacts must stay private.

```
python tools/mac_classifier/prepare.py <experiment-root>/data <experiment-root>/tensors
python tools/mac_classifier/train.py <experiment-root> bilstm-include-v2-seed20261204 <source-git-commit>
```

`prepare.py` checks the published release and assignment hashes, every shard, all corrected labels and clip identities. The transform places 18 named body landmarks and 21 joints of each hand in fixed positions, centers on the neck or nose and resamples to 60 frames. Persist its version in any demo consuming the checkpoint. The legacy embedding-output MLX app expects a different interface. The model predicts one of 262 isolated sign labels. Signer identities are unavailable in this release.

One process owns the external lock. There is no elapsed-time, trial-count, or epoch cap. Select the minimum completed validation cross-entropy. Finish after ten full validation epochs without a cumulative decrease of 0.0001. Data and numerical failures stop with diagnostics. On ordinary interruption the same run ID and source revision recover the epoch boundary, optimizer, random generators and best weights. Within-epoch updates may be repeated after an interruption; the most recent completed epoch is the recovery boundary. Test clips are scored after model selection. Per-epoch fractions use 0–1. Macro-F1 averages over all 262 classes. The learning curves, checkpoint, model configuration, reload parity, per-clip/class evidence and confusion matrix are saved together. `classifier.predict(bundle_dir, raw_frames)` consumes released JSONL frame dictionaries and returns the five most probable labels.

To materialize just the pinned inputs on another machine, sign in privately with the Hugging Face CLI using a read credential for the dataset. Set `SLT_EXPERIMENT_ROOT` to a private directory on a volume with space for the training tensors and checkpoints. Run from the repository root:

```sh
umask 077
hf download spsarolkar/AI4Bharat-INCLUDE-keypoints --repo-type dataset \
  --revision 94e40d1d22ff9df69fe8382812959f0dd8d607e1 \
  --include 'metadata/split-v2.json' 'SHA256SUMS.txt' 'schema.json' 'data/apple-vision/*/*.jsonl.gz' \
  --local-dir "${SLT_EXPERIMENT_ROOT:?set a private experiment directory}/data"
python tools/mac_classifier/prepare.py "$SLT_EXPERIMENT_ROOT/data" "$SLT_EXPERIMENT_ROOT/tensors"
```

The [Transformer guide](../transformer_trials/README.md) uses these same inputs and assignments. The [analysis guide](../model_analysis/README.md) describes the three-model comparison and validation studies.
