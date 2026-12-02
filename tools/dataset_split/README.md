# Reproduce the INCLUDE v2 split tooling

Use this tooling with the aligned INCLUDE metadata. The pinned video release contains 4,257 clips
and 262 signs. The training, validation and test sets contain 3,384, 486 and 387 clips respectively.
The split is clip-level. Signer and recording independence remain unverified. Train new checkpoints
for comparisons because 291 clips in the new test split were previously training examples.

Run the synthetic packaging, alignment and VideoFolder metadata checks from the repository root.

```sh
python3 -B -m unittest discover -s tools/dataset_split -p 'test_*.py' -v
```

Compile the manifest exporter on a Mac with Swift 6.2 or later.

```sh
swiftc SignLanguageTranslate/Features/Training/Logic/StratifiedSplitPolicy.swift tools/dataset_split/ExportSplitManifest.swift -o /tmp/export-include-split
/tmp/export-include-split CLIPS.jsonl SOURCE_REVISION OUTPUT.json
```

The exporter reads clip metadata with corrected word labels and stable video IDs. The source revision
is the full 40-character metadata revision. The frozen assignment digest is `990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba`.
The repack, alignment and preparation commands document the required input files with `--help`.
Keep input videos, keypoints, generated manifests and model weights outside the Git source tree.

[Aligned video release](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-dataset/tree/6c3e75429a36680db0831793504cbe5be0b2256e)
