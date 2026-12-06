# Package the frozen stratified split

`repack.py` is a Python standard-library tool. It reads the original checksum-verified
feature release, the current corrected clip metadata, and the Swift-generated frozen
assignment manifest. It writes a new complete dataset tree into a new or empty directory.
It does not access the network, change the original release, publish files, or train models.

```bash
python3 tools/dataset_split/repack.py \
  --base ORIGINAL_RELEASE \
  --metadata CURRENT_CLIPS_JSONL \
  --corrections CURRENT_LABEL_CORRECTIONS_JSONL \
  --manifest STRATIFIED_V2_MANIFEST_JSON \
  --source-checksums PINNED_CURRENT_SHA256SUMS_TXT \
  --attributes PINNED_CURRENT_GITATTRIBUTES \
  --output NEW_EMPTY_DATASET_DIRECTORY
```

The current metadata, correction overlay, checksum list and `.gitattributes` must come
from the manifest's full `source_revision`. Obtain private files through a secure
authenticated client; credentials are not packaging inputs. The original release
contains 4,257 clips, 273,515 saved frames and 262 words. Publication documentation
records the original and corrected source revisions.

The tool checks original file hashes, inventories current auxiliary files, reconciles
all nine documented label corrections, and requires one-to-one manifest membership.
It preserves every frame and every field except labels and split, keeps native archive
bytes, writes deterministic gzip shards of at most 128 clips, then independently reads
the emitted shards back. Every word must occur in all three splits. Missing signer
identities and video-content hashes prevent stronger independence claims.

Output includes fresh dataset/Colab/recovery/schema documentation, split membership,
per-word coverage, a preservation receipt and a complete checksum manifest. It contains
private clip metadata and belongs in the private dataset repository, not this source repo.
Use a separate version branch with an immutable commit. Remove obsolete data shards only
on that branch; preserve main, prior dataset revisions, model weights and the live demo.

V2 test clips can have appeared in historical training sets. Future model comparisons
must freeze the common vocabulary, preprocessing, initialization and equal epoch budget
before training. Existing checkpoints do not gain unseen-test provenance from a new split.

Run the small synthetic preservation/rejection tests with:

```bash
python3 -m unittest discover -s tools/dataset_split -p 'test_repack.py' -v
```

## Use aligned videos

The [private aligned revision](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-keypoints/tree/0ff44bd7d901424bd61afa7b557b96048c608cd4) contains `metadata/video-alignment-v2.jsonl`. Use `video_id` to join it to keypoints and `split` for membership. The manifest covers all 4,257 clips. A row has either a pinned `public_video_url` or an `official_archive` locator.

Open the public video URL directly when available. To retrieve one archive-backed clip, use its `video_id` and the downloaded index. The helper reads just the local ZIP header, filename and compressed member and checks the decoded byte count and CRC. It writes to a new output path.

```bash
python3 tools/dataset_split/fetch_archive_clip.py \
  --index /path/to/video-alignment-v2.jsonl \
  --video-id CLIP_ID --output /tmp/single-clip.mp4
```

To reproduce the index, run `align_videos.py --clips CLIPS.jsonl --manifest SPLIT_V2.json --inventory PUBLIC_TREE.json --official-locators LOCATORS.jsonl --output NEW_DIRECTORY`. Supply metadata from the exact v2 and public video revisions recorded in the release. The public inventory contains `revision`, sorted `paths` and a `sizes` map. The official locator rows contain `video_id` and the fields of `official_archive` from the published index. The tool verifies these inputs against the frozen assignments and requires every clip to resolve to exactly one source.

## Recover and publish the complete video dataset

`recover_missing_videos.py` reads exactly the official archive members listed in the pinned private alignment index. It verifies each member's filename, ZIP CRC and decoded byte count, then writes the clip and its SHA-256 receipt. Use about 7 GB of free space and a task directory outside tracked source. Reusing the same directory resumes from validated completed files.

```bash
python3 tools/dataset_split/recover_missing_videos.py \
  --index ALIGNMENT.jsonl --output RECOVERED_DIRECTORY --workers 8

python3 tools/dataset_split/prepare_video_v2.py \
  --assignment SPLIT_V2.json --alignment ALIGNMENT.jsonl \
  --inventory PUBLIC_TREE.json --output NEW_STAGE_DIRECTORY
```

`publish_video_v2.py` uses `huggingface_hub` 0.36.2 in a separate environment and an authenticated `spsarolkar` session. It copies the pinned mirror objects by their LFS hashes on Hugging Face, uploads recovered clips in batches, and verifies the full staged inventory before creating the public `aligned-v2` branch. The staging directory separates the public README and manifests from private local operation inputs.

```bash
python tools/dataset_split/publish_video_v2.py \
  --stage NEW_STAGE_DIRECTORY --index ALIGNMENT.jsonl \
  --recovered RECOVERED_DIRECTORY --verify-dir SMALL_METADATA_READBACK \
  --receipt PUBLICATION_RECEIPT.json
```

Use the same staging branch to resume an interrupted upload. If the recovery command finishes with failures, resolve those first and rerun it against the same destination. For the published release, use the `include-v2` VideoFolder configuration at [the verified video revision](https://huggingface.co/datasets/spsarolkar/AI4Bharat-INCLUDE-dataset/tree/6c3e75429a36680db0831793504cbe5be0b2256e). Join it to the keypoints by `video_id`.
