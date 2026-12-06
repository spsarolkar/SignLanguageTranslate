# Stratified split v2

Create a reproducible three-way split for later model comparisons. Use the corrected INCLUDE clip metadata at `4b6668cee69e0c9812e8bf2fd92092d35ae47822` and the original Apple Vision feature payload. Use an 80/10/10 target with seed `20261127`.

- [x] Replace the rounding remainder allocator with a shared Swift policy. Validate percentages and clip identity. Allocate each sign independently and guarantee one clip per requested split when possible. For one clip reserve training. For two clips reserve training and test. Assign membership using a seed and the stable clip ID, independent of input order.
- [x] Wire the training dashboard's explicit dataset split action to the same policy for the selected dataset. Confirm applying new assignments when it can replace existing splits. Keep the existing training fallback validation setting separate from the persisted three-way policy.
- [x] Generate an assignment manifest from the corrected metadata. Repack the Hugging Face training, validation and test shards using that manifest, preserve every feature frame and the native archives, and carry the corrected labels into both metadata and shard rows.
- [x] Verify full clip and feature membership, disjoint clip IDs and feature hashes, reproducibility, and support for every sign in every split. Signer IDs and source video hashes are unavailable, so report clip separation at that level.
- [x] Build and test the app and verify an exact private Hugging Face publication on a new branch. Preserve existing revision references for previous checkpoints and the live demo.

The new split will be shared by the three future comparison runs. Freeze their eligible vocabulary and preprocessing, initialization policy and equal completed epoch budget before training. The six missing saved word embeddings require a common vocabulary decision for embedding-output comparisons. Use the test set for final evaluation after model selection on validation. Earlier checkpoints retain their original split provenance.

## Assignment verification

| Split | Clips | Signs |
| --- | ---: | ---: |
| Training | 3,384 | 262 |
| Validation | 486 | 262 |
| Test | 387 | 262 |

The policy allocates within each sign and reserves coverage before filling the target quotas. Test support is one clip for 137 signs and two clips for 125 signs. The manifest contains 4,257 distinct clip IDs and has SHA-256 `990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba`. Reversing source row order yielded identical manifest bytes. The dashboard reproduces membership when the selected dataset has the same clip paths and corrected word labels.

291 new test clips were assigned to training in the previous dataset revision. Use newly initialized runs for the comparison and evaluate each historical checkpoint with its original data provenance. An embedding-output comparison using the existing 256-label vocabulary has 3,291 training, 474 validation and 376 test clips with all 256 signs present in each split. Verify the chosen models' actual eligible inputs and completed epochs before ranking them.

## Reproduce the manifest

Run from the repository root. Use the exact source revision's `metadata/clips.jsonl` and a new output path.

```sh
swiftc -swift-version 5 -parse-as-library \
  SignLanguageTranslate/Features/Training/Logic/StratifiedSplitPolicy.swift \
  tools/dataset_split/ExportSplitManifest.swift \
  -o /tmp/export-split-manifest
/tmp/export-split-manifest "$CORRECTED_CLIP_METADATA" \
  4b6668cee69e0c9812e8bf2fd92092d35ae47822 "$SPLIT_MANIFEST"
```

See the [packaging instructions](../../tools/dataset_split/README.md) for assembling the dataset from this manifest. All 35 shards were reopened and reconciled with the frozen assignment and original feature payload. The independent source audit downloaded and hashed the five changed source shards. Their 640 records and 42,488 frames differed only in nine documented labels. All 15 original native archives retain their source hashes.

The staged release has 64 files totaling 507,114,241 bytes. The release checksum manifest has SHA-256 `769e6b0e84064e2a3608449e876c8fbb547e0927f44642bc5b7bcc3b051f6124`. The simulator build and all six split tests passed. All eight packager tests passed. The full suite recorded 903 passes, 46 skips and the two existing download failures listed in [status](../status.md).

## Published dataset

The private [`stratified-v2` release](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-keypoints/tree/94e40d1d22ff9df69fe8382812959f0dd8d607e1) is pinned to `94e40d1d22ff9df69fe8382812959f0dd8d607e1`. A fresh download of this exact commit matched all 64 staged files by SHA-256. The Hub's `main` branch remains at the corrected source revision. The assignment file for comparison runs is `metadata/split-v2.json`.

## Video alignment

- [x] Reconcile the pinned private clip metadata and v2 assignment manifest against the pinned public video tree and official archive indexes. Verify source category, class, filename and recorded byte count.
- [x] Publish one row per clip on the private release branch. Reopen the changed files and verify that the inherited dataset payload matches the v2 parent.

The [private aligned release](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-keypoints/tree/0ff44bd7d901424bd61afa7b557b96048c608cd4) adds `metadata/video-alignment-v2.jsonl`. It maps 3,652 clips to pinned public video URLs and the remaining 605 clips to members in 28 official INCLUDE ZIP archives. Every clip retains its v2 `video_id`, corrected word and split. Select data using `split`. The split names in the mirror URLs are the original storage folders.

The 605 members total 6,639,296,634 compressed bytes and 6,693,196,208 decoded bytes. The bounded reader fetched one 7,322,733-byte compressed member, verified its 7,410,592-byte decoded size, CRC32 and MP4 header, and discarded the bytes. The full corpus and archive payloads were not required for the metadata release.

Exactly five new or updated metadata files were downloaded and hashed against the release. The remaining 62 files matched the parent's object metadata. Index SHA-256 `97aa2c54db273e89b0e1ec507b6b90c78d2e3e489ed8cbe3e638b0df0607b597`. Local use and reproducibility are documented in [the split tools README](../../tools/dataset_split/README.md).

## Complete video release

- [x] Recover exactly the 605 archive-backed clips by bounded byte-range requests. Verify each decoded file against the official ZIP member size and CRC and record its SHA-256.
- [x] Create an aligned video tree on a staging branch of the existing public mirror. Copy the 3,652 already-hosted video objects by their pinned Hugging Face LFS references and upload the 605 recovered videos.
- [x] Verify all 4,257 video objects, labels and split assignments against the keypoint manifest. Verify the dataset card and its three video splits, then publish `aligned-v2` at the verified commit.

The public [`aligned-v2` video release](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-dataset/tree/6c3e75429a36680db0831793504cbe5be0b2256e) uses the `include-v2` configuration. It carries 3,384 train, 486 validation and 387 test clips with all 262 signs in every split. The release manifest joins to `metadata/split-v2.json` by `video_id` and preserves every corrected word and split assignment.

The exact-range recovery verified all 605 official ZIP members, totaling 6,693,196,208 decoded bytes. Hugging Face reused the other 3,652 video objects server-side. The release tree matched all 4,257 expected video sizes and SHA-256 hashes, with no byte-identical videos across splits. `SHA256SUMS.txt` has SHA-256 `89c12199da719c6b721dbb177a559ec7565ac3d4a4b03fa8448df9caca037a60`.

A fresh anonymous streaming smoke test with `datasets` 5.2.0 read a metadata row from each split using `.decode(False)` and fetched zero video payloads. The original public `main` remains at `d12293ab05cb5dc2cb6a342c364132a18adc49c9`.
