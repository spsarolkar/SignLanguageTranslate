#!/usr/bin/env python3
"""Prepare public VideoFolder metadata and a separate local upload inventory."""

import argparse
from collections import Counter
import json
from pathlib import Path
from urllib.parse import quote

from align_videos import ASSIGNMENT_SHA256, KEYPOINT_REPO, KEYPOINT_REVISION, VIDEO_REPO, VIDEO_REVISION, source_key
from repack import SPLITS, keyed, read_jsonl, require, sha256, write_json, write_jsonl


ALIGNMENT_SHA256 = "97aa2c54db273e89b0e1ec507b6b90c78d2e3e489ed8cbe3e638b0df0607b597"
INVENTORY_SHA256 = "958d08a74549ddfa58582036f7a92a4bcb5b34010c37201ee5e1bbd32bc3331b"
SPLIT_COUNTS = {"train": 3384, "validation": 486, "test": 387}
ARCHIVE_COUNTS = {"train": 461, "validation": 90, "test": 54}
WORD_COUNT = 262


def build_operations(assignments, alignment, inventory):
    require(inventory["revision"] == VIDEO_REVISION, "Expected the pinned public video revision")
    paths, sizes = inventory["paths"], inventory["sizes"]
    require(len(paths) == len(sizes) and set(paths) == sizes.keys(), "Public inventory is inconsistent")
    require(assignments.keys() == alignment.keys() and bool(assignments), "Alignment has different clip IDs")

    used = set()
    operations = []
    for identity, assignment in sorted(assignments.items()):
        row = alignment[identity]
        split, word = assignment["split"], assignment["word"]
        require(split in SPLITS and isinstance(word, str) and bool(word.strip()), "Invalid assignment")
        require(row["split"] == split and row["word"] == word, "Alignment differs from the frozen split or word")
        source_path = row["public_video_path"]
        archive = row["official_archive"]
        require((source_path is None) != (archive is None), "Expected a single video source")
        if source_path is not None:
            require(source_path in sizes and source_path not in used, "Unknown or repeated mirror source")
            source_key(source_path, public=True)
            require(Path(source_path).suffix.lower() == ".mov", "Unexpected mirror video extension")
            expected_url = f"https://huggingface.co/datasets/{VIDEO_REPO}/resolve/{VIDEO_REVISION}/{quote(source_path)}"
            require(row["public_video_url"] == expected_url, "Mirror URL differs from the pinned source")
            used.add(source_path)
            source, suffix, size = "mirror", ".mov", sizes[source_path]
        else:
            require(row["public_video_url"] is None, "Archive clip has a mirror URL")
            require(Path(archive["member_path"]).suffix.lower() == ".mp4", "Unexpected archive video extension")
            source, suffix, size = "archive", ".mp4", archive["uncompressed_bytes"]
        require(type(size) is int and size > 0, "Invalid video size")
        operations.append({"video_id": identity, "word": word, "split": split,
                           "path": f"data/{split}/{identity}{suffix}", "source": source,
                           "source_path": source_path, "bytes": size})
    return operations


def release_card():
    config = "\n".join(
        f"  - split: {split}\n"
        f"    path: ['data/{split}/*.mov', 'data/{split}/*.mp4', 'data/{split}/metadata.jsonl']"
        for split in SPLITS
    )
    return f"""---
license: cc-by-4.0
pretty_name: INCLUDE videos, aligned split v2
task_categories:
- video-classification
tags:
- indian-sign-language
- sign-language
configs:
- config_name: include-v2
  default: true
  data_files:
{config}
---

# INCLUDE videos, aligned split v2

This release contains 4,257 Indian Sign Language videos. It uses the same clip IDs,
labels, and train, validation, and test assignments as the frozen v2 keypoint dataset.
Each split covers all 262 sign labels.

| Split | Videos | Existing mirror files | Recovered from original archives |
| --- | ---: | ---: | ---: |
| Train | 3,384 | 2,923 | 461 |
| Validation | 486 | 396 | 90 |
| Test | 387 | 333 | 54 |

The v2 allocator used a target of 80% train, 10% validation, and 10% test and reserved
examples for each sign in each feasible split. The table reports the realized counts.
The `video_id` column joins video records to keypoints at the
[exact keypoint revision](https://huggingface.co/datasets/{KEYPOINT_REPO}/tree/{KEYPOINT_REVISION}).
The frozen assignment manifest has SHA-256 `{ASSIGNMENT_SHA256}`.
`metadata/video-v2.jsonl` lists each video path, split, label, and size in bytes.

## Load the dataset

```python
from datasets import load_dataset

ds = load_dataset("{VIDEO_REPO}", "include-v2",
                  revision="aligned-v2", streaming=True)
example = next(iter(ds["test"].decode(False)))
```

Pin the full release commit in place of `aligned-v2` for reproducible runs. The
example exposes the video reference and metadata before decoding. Use the assigned
splits for every model in the comparison. This is a clip-level split. Signer and
session independence remain unverified.

## Source and attribution

Videos are from AI4Bharat's [INCLUDE dataset](https://huggingface.co/datasets/ai4bharat/INCLUDE),
licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Cite Sridhar et al., *INCLUDE: A Large Scale Dataset for Indian Sign Language Recognition*,
ACM Multimedia 2020 ([paper DOI](https://doi.org/10.1145/3394171.3413528),
[original video archives](https://zenodo.org/records/4010759)). This release retains the
original video bytes and applies the v2 assignments and corrected labels.
The existing mirror source revision is `{VIDEO_REVISION}`. The other 605 videos
were recovered from the original INCLUDE archives.
"""


def prepare(assignment_path, alignment_path, inventory_path, output):
    require(sha256(assignment_path) == ASSIGNMENT_SHA256, "Unexpected frozen keypoint assignment checksum")
    require(sha256(alignment_path) == ALIGNMENT_SHA256, "Unexpected pinned alignment checksum")
    require(sha256(inventory_path) == INVENTORY_SHA256, "Unexpected pinned mirror inventory checksum")
    assignments = keyed(json.loads(assignment_path.read_text())["assignments"], "assignment")
    alignment = keyed(read_jsonl(alignment_path), "aligned video")
    operations = build_operations(assignments, alignment, json.loads(inventory_path.read_text()))
    require(Counter(row["split"] for row in operations) == SPLIT_COUNTS, "Release split counts differ")
    require(Counter(row["split"] for row in operations if row["source"] == "archive") == ARCHIVE_COUNTS,
            "Recovered clip counts differ")
    for split in SPLITS:
        require(len({row["word"] for row in operations if row["split"] == split}) == WORD_COUNT,
                "Release does not cover all signs in every split")

    output.mkdir(parents=True, exist_ok=False)
    release = output / "release"
    public_rows = [{key: value for key, value in row.items() if key != "source_path"} for row in operations]
    index = release / "metadata/video-v2.jsonl"
    write_jsonl(index, public_rows)
    summary = {"version": 2, "clips": len(operations), "signs": WORD_COUNT, "splits": SPLIT_COUNTS,
               "recovered_per_split": ARCHIVE_COUNTS, "keypoint_revision": KEYPOINT_REVISION,
               "previous_mirror_revision": VIDEO_REVISION, "assignment_sha256": ASSIGNMENT_SHA256,
               "index_sha256": sha256(index)}
    write_json(release / "metadata/video-v2-summary.json", summary)
    for split in SPLITS:
        rows = [{"file_name": Path(row["path"]).name, "video_id": row["video_id"],
                 "word": row["word"], "split": split} for row in operations if row["split"] == split]
        write_jsonl(release / f"data/{split}/metadata.jsonl", rows)
    (release / "README.md").write_text(release_card(), encoding="utf-8")
    write_json(output / "operations.json", operations)
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("assignment", "alignment", "inventory", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(prepare(args.assignment, args.alignment, args.inventory, args.output)))


if __name__ == "__main__":
    main()
