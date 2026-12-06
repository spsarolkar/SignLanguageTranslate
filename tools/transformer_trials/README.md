# Corrected INCLUDE Transformer comparison

Train the complete-clip Transformer followed by the streaming Transformer on the same fixed clip IDs, targets, 262 classes, seed, optimizer, batch size and validation-loss stopping rule as the prior BiLSTM. Both attention models use two pre-normalized attention blocks, four heads, width 64 and a 128-wide feed-forward layer. Their stopping point is chosen independently with patience ten complete validation passes and a minimum improvement of 0.0001. Test scores are computed after checkpoint selection.

The offline encoder consumes the same 60 canonical input frames as the BiLSTM, averaging neighboring triplets into 20 tokens. The online encoder accepts original Apple Vision measurements in arrival order, emitting a token at frame zero and every third observed frame. It stores per-layer attention keys and values and a running prefix representation. At each 250-ms observation tick it can confirm after three consecutive equal top choices. The streaming model trains against the last valid causal prefix of each training clip. It uses no total-duration input, length-normalized positions, post-result calibration or confidence cutoff. Replays report first confirmations, errors, abstentions, latency and correspondence to full-sequence outputs. Each clip starts a new stream. Report segmentation and continuous untrimmed live inference separately.

Prepare the corrected dataset once with the BiLSTM preparation script described in [the baseline guide](../mac_classifier/README.md). Run each training command in a separate process, one at a time. Use a fresh run ID when changing the source or experiment. Each run writes its outputs under the experiment root and uses the same training lock. A restart with the same ID and source revision resumes at the last completed epoch.

```sh
commit=$(git rev-parse HEAD)
python tools/transformer_trials/train.py "$SLT_EXPERIMENT_ROOT" offline-001 "$commit" Transformer
python tools/transformer_trials/train.py "$SLT_EXPERIMENT_ROOT" streaming-001 "$commit" StreamingTransformer
```

Run `python tools/transformer_trials/test_trials.py` for three inference-contract tests on generated landmarks. Set `SLT_DATASET_DIR="$SLT_EXPERIMENT_ROOT/data"` to run the same checks using a real validation clip.
