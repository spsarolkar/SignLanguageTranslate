#!/usr/bin/env python3
"""Create a verified, deterministic v2 dataset tree without network access.

The original release is read-only. Its native archives and feature values are
preserved; corrected metadata supplies current labels and the frozen assignment
manifest supplies the new split. The publisher must use a new branch/revision.
"""

from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import gzip
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
from typing import Any


SPLITS = ("train", "validation", "test")
REPOSITORY = "spsarolkar/AI4Bharat-INCLUDE-keypoints"
ORIGINAL_REVISION = "8a17a31ce8803cc1d5689f6249d088236d684943"
EXPECTED = (4257, 273515, 262)
SHARD_RECORDS = 128


class RepackError(ValueError):
    """An input or preservation invariant failed."""


def require(condition: bool, message: str) -> None:
    if not condition:
        raise RepackError(message)


def canonical(value: Any) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":"),
                      ensure_ascii=False, allow_nan=False).encode("utf-8")


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def checksum_manifest(path: Path) -> dict[str, str]:
    result: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        digest, relative = line.split(maxsplit=1)
        relative = relative.lstrip("*")
        safe = PurePosixPath(relative)
        require(bool(re.fullmatch(r"[0-9a-f]{64}", digest)), "Invalid checksum digest")
        require(not safe.is_absolute() and ".." not in safe.parts and relative != ".",
                "Unsafe checksum path")
        require(relative not in result, "Duplicate checksum path")
        result[relative] = digest
    require(bool(result), "Checksum manifest is empty")
    return result


def read_jsonl(path: Path) -> list[dict[str, Any]]:
    with path.open(encoding="utf-8") as stream:
        return [json.loads(line) for line in stream if line.strip()]


def keyed(rows: list[dict[str, Any]], label: str) -> dict[str, dict[str, Any]]:
    result = {}
    for row in rows:
        identity = row.get("video_id")
        require(isinstance(identity, str) and bool(re.fullmatch(r"[0-9a-f]{64}", identity)),
                f"Invalid {label} clip identity")
        require(identity not in result, f"Duplicate {label} clip identity")
        result[identity] = row
    return result


def word(row: dict[str, Any]) -> str:
    labels = row.get("labels", [])
    words = [item["name"] for item in labels if item.get("type") == "word"]
    categories = [item["name"] for item in labels if item.get("type") == "category"]
    require(len(words) == len(categories) == 1, "Each clip needs one word and category")
    return words[0]


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n",
                    encoding="utf-8")


def write_jsonl(path: Path, rows: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as stream:
        for row in rows:
            stream.write(canonical(row) + b"\n")


def write_shard(path: Path, rows: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as raw:
        # No output filename or wall-clock timestamp is embedded in the header.
        with gzip.GzipFile(filename="", fileobj=raw, mode="wb", mtime=0,
                           compresslevel=9) as stream:
            for row in rows:
                stream.write(canonical(row) + b"\n")


def documents(total: int, frames: int, labels: int, split_counts: Counter,
              manifest: dict[str, Any], manifest_digest: str, correction_count: int,
              shard_counts: dict[str, int], original_counts: Counter) -> tuple[str, str]:
    percentages = manifest["percentages"]
    revision = manifest["source_revision"]
    table = "\n".join(f"| {split} | {split_counts[split]:,} | {shard_counts[split]} |"
                      for split in SPLITS)
    readme = f"""---
license: cc-by-4.0
pretty_name: INCLUDE keypoints - stratified split v2
tags:
- sign-language
- keypoints
- apple-vision
configs:
- config_name: apple-vision
  default: true
  data_files:
  - split: train
    path: data/apple-vision/train/*.jsonl.gz
  - split: validation
    path: data/apple-vision/validation/*.jsonl.gz
  - split: test
    path: data/apple-vision/test/*.jsonl.gz
---

# INCLUDE keypoints - stratified split v2

This version contains **{total:,} clips / {frames:,} saved frames** and **{labels} word labels**.
It uses corrected metadata from `{revision}` and preserves the original Apple Vision
features copied from the iPad on 4 November 2026. It introduces a new frozen split;
it does not change existing model weights or the live demo's pinned dataset.

| Split | Clips | Shards |
|---|---:|---:|
{table}

## Split contract

The target is {percentages['train']}/{percentages['validation']}/{percentages['test']}
percent with seed `{manifest['seed']}`. Allocation is stratified by the stored word
label. Every word is represented in every split. Small per-word counts and minimum
coverage mean the aggregate percentages differ from the requested target.
Membership is frozen in `metadata/split-v2.json`, SHA-256 `{manifest_digest}`.
Use the same full dataset commit and this manifest for all future comparison runs.

This is a clip-level partition, not a signer-disjoint or session-disjoint claim.
The saved records have no signer/session identifiers, and source-video hashes are
unavailable. Clip IDs and original native-feature hashes are unique and disjoint
across these splits. Filename or feature identity cannot establish signer identity.

The original assignments were {original_counts["train"]:,} train / {original_counts["validation"]:,} validation / {original_counts["test"]:,} test.
They are retained as aggregate provenance in `metadata/repack-report.json`; use the
original revision `{ORIGINAL_REVISION}` for the frozen legacy evaluation. The v2
test set can include clips used to train older checkpoints. It must not be presented
as unseen test data for those checkpoints. Future equal-epoch comparisons should
freeze initialization, eligible vocabulary, preprocessing and epoch budget before
training, select models on validation, and use test only for final evaluation.

## Labels and features

The {correction_count} current label corrections are carried into both metadata and
shard records. The correction overlay is retained in
`metadata/label-corrections.jsonl`; it describes the original revision and has not
been re-reviewed during repacking. Category labels and source paths are preserved.
The word Clock occurs in Home as well as Electronics, so category-plus-word groups
are not the same as the {labels} word labels used for stratification.

Every saved frame, timestamp and named body/hand landmark is preserved semantically.
No resampling, augmentation, clipping, interpolation, extraction or video download
is performed. Native archive bytes and `metadata/native-files.json` are unchanged.
The raw detector's array order is historical, not a canonical skeleton order.
Coordinates retain x/y, optional z and detector confidence. Existing extraction
records do not identify the precise Vision model/request revision or OS version.

There are 256 saved 384-value target embeddings. Attack, Colour, Grey, India,
Neighbour and T-Shirt have no saved embedding; their clips remain in every split.
Embedding-output model comparisons need an explicit common-vocabulary decision.
Generating replacement embeddings changes the target space. This release does
not establish a Python training adapter or cross-platform model equivalence.

## Files and integrity

- `data/apple-vision/<split>/*.jsonl.gz`: at most {SHARD_RECORDS} clips per shard,
  with deterministic gzip headers; each row includes the new split and labels.
- `metadata/clips.jsonl`: the same clip identities, labels and split assignments.
- `metadata/split-v2.json`: frozen assignment manifest.
- `metadata/split-v2-summary.json`: per-word coverage and provenance.
- `metadata/repack-report.json`: preservation and split verification receipt.
- `metadata/vocabulary.json` and `metadata/quality-summary.json`: unchanged inputs.
- `native/apple-vision/*.tar.gz`: original feature backups, unchanged.
- `SHA256SUMS.txt`: checksums of every staged payload except itself.

The repository remains private. Authenticate through a secure login, and pin the
full published v2 commit for downloads. See `COLAB.md`, `schema.json` and `RECOVERY.md`.
The original source videos must be retained separately for playback and extraction.

Source: [AI4Bharat INCLUDE](https://zenodo.org/records/4010759), described in Sridhar
et al., *INCLUDE: A Large Scale Dataset for Indian Sign Language Recognition*,
ACM Multimedia 2020, [DOI](https://doi.org/10.1145/3394171.3413528).
The [publisher's dataset card](https://huggingface.co/datasets/ai4bharat/INCLUDE)
declares CC BY 4.0. This derived keypoint release preserves attribution and contains
no video bytes. No new accuracy or hardware-performance claim is made.
"""
    colab = f"""# Load stratified split v2

Authenticate interactively with `huggingface_hub.notebook_login()` in Colab, or
`huggingface_hub.login()` on a computer. Never include a credential in notebook
source. Set `V2_COMMIT` to the full immutable commit published for this version.

```python
from datasets import load_dataset

ds = load_dataset(
    "{REPOSITORY}", name="apple-vision", revision=V2_COMMIT, streaming=True,
)
clip = next(iter(ds["train"]))
assert clip["split"] == "train"
```

The splits are {split_counts['train']:,} train, {split_counts['validation']:,}
validation and {split_counts['test']:,} test clips. They replace the historical
saved assignments only in this version. Use the same manifest, seed and exact
revision for every model and extractor in a comparison; do not recompute splits.

`metadata/split-v2.json` records word-level stratification and the frozen membership.
`metadata/split-v2-summary.json` verifies all {labels} words in all three splits.
These splits do not establish signer or session independence. Earlier trained
weights may have seen v2 test clips; they require separate historical provenance.

The full native sequences have not been converted into a training tensor. Preserve
the intended x/y/confidence feature contract and landmark identities in any adapter.
Use the saved target embeddings for compatible embedding-output models. Six labels
have no saved vector; freeze a shared eligible vocabulary before comparing models.
No training, fine-tuning or model inference is performed by this dataset repack.
"""
    return readme, colab


def repack(*, base: Path, metadata: Path, corrections: Path, manifest_path: Path,
           source_checksums: Path, attributes: Path, output: Path,
           expected: tuple[int, int, int] = EXPECTED) -> dict[str, Any]:
    base = base.resolve(strict=True)
    output = output.absolute()
    require(not output.is_symlink(), "Output cannot be a symlink")
    require(not output.exists() or (output.is_dir() and not any(output.iterdir())),
            "Output must be a new or empty directory")
    resolved_output = output.resolve()
    require(base != resolved_output and base not in resolved_output.parents
            and resolved_output not in base.parents, "Output overlaps original release")
    original_checksums = checksum_manifest(base / "SHA256SUMS.txt")
    base_files = {str(path.relative_to(base)) for path in base.rglob("*") if path.is_file()}
    require(base_files == set(original_checksums) | {"SHA256SUMS.txt"},
            "Original release contains missing or unlisted files")
    for relative, digest in original_checksums.items():
        path = base / relative
        require(not path.is_symlink() and sha256(path) == digest,
                f"Original release checksum failed: {relative}")

    current_checksums = checksum_manifest(source_checksums)
    require(set(current_checksums) == set(original_checksums) | {"metadata/label-corrections.jsonl"},
            "Current remote inventory changed; review all new/removed auxiliary files")
    require(sha256(metadata) == current_checksums["metadata/clips.jsonl"],
            "Corrected metadata does not match pinned current checksums")
    require(sha256(corrections) == current_checksums["metadata/label-corrections.jsonl"],
            "Correction overlay does not match pinned current checksums")
    changed_remote = sorted(relative for relative, digest in current_checksums.items()
                            if original_checksums.get(relative) != digest)
    for relative in changed_remote:
        require(relative.startswith("data/apple-vision/") or relative in {
            "metadata/clips.jsonl", "metadata/label-corrections.jsonl"},
            f"Changed auxiliary file requires an explicit current copy: {relative}")

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    require(manifest.get("version") == 2, "Expected assignment manifest version 2")
    require(bool(re.fullmatch(r"[0-9a-f]{40}", manifest.get("source_revision", ""))),
            "Expected a full pinned source revision")
    require(manifest.get("seed") == 20261127, "Unexpected frozen seed")
    require(manifest.get("percentages") == {"train": 80, "validation": 10, "test": 10},
            "Unexpected split percentages")
    assignments = keyed(manifest.get("assignments", []), "assignment")
    require(list(assignments) == sorted(assignments), "Assignments must be sorted by video_id")
    original = keyed(read_jsonl(base / "metadata/clips.jsonl"), "original metadata")
    current = keyed(read_jsonl(metadata), "corrected metadata")
    correction_rows = keyed(read_jsonl(corrections), "correction overlay")
    require(original.keys() == current.keys() == assignments.keys(),
            "Assignments and source metadata need identical one-to-one clip membership")
    require(len(current) == expected[0], "Unexpected clip population")
    require(len({row["source_video_path"] for row in current.values()}) == len(current),
            "Duplicate source-video paths")
    require(len({row["native_feature_sha256"] for row in current.values()}) == len(current),
            "Duplicate native-feature hashes would leak between splits")

    changed_labels = set()
    old_counts = Counter()
    new_counts = Counter()
    per_word = defaultdict(Counter)
    new_metadata = {}
    for identity, row in current.items():
        previous = original[identity]
        differences = {key for key in row.keys() | previous.keys()
                       if row.get(key) != previous.get(key)}
        require(differences <= {"labels"}, "Current metadata changed more than documented labels")
        if differences:
            changed_labels.add(identity)
        require(row["split"] in SPLITS, "Invalid historical split")
        assigned = assignments[identity]
        require(assigned.get("word") == word(row), "Assignment uses an outdated/corrupt word label")
        require(assigned.get("split") in SPLITS, "Invalid assigned split")
        old_counts[row["split"]] += 1
        new_counts[assigned["split"]] += 1
        per_word[word(row)][assigned["split"]] += 1
        new_metadata[identity] = {**row, "split": assigned["split"]}
    require(changed_labels == correction_rows.keys(), "Label changes do not match correction overlay")
    for identity, correction in correction_rows.items():
        require(correction.get("base_revision") == ORIGINAL_REVISION,
                "Correction targets a different original revision")
        require(correction["split"] == original[identity]["split"], "Correction historical split differs")
        require(correction["source_video_path"] == original[identity]["source_video_path"],
                "Correction source path differs")
        require(correction["native_feature_sha256"] == original[identity]["native_feature_sha256"],
                "Correction native-feature hash differs")
        old_word = next(label for label in original[identity]["labels"] if label["type"] == "word")
        new_word = next(label for label in current[identity]["labels"] if label["type"] == "word")
        require(correction["original_word"] == old_word and correction["corrected_word"] == new_word,
                "Correction does not explain the exact stored label change")
    require(len(per_word) == expected[2], "Unexpected number of word labels")
    require(all(all(counts[split] > 0 for split in SPLITS) for counts in per_word.values()),
            "Every word must be represented in all three splits")

    # Keep only small per-clip digests and pending shard buffers in memory.
    output.mkdir(parents=True, exist_ok=True)
    for relative in sorted(original_checksums):
        if relative.startswith("data/apple-vision/") or relative == "metadata/clips.jsonl":
            continue
        destination = output / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(base / relative, destination)
    shutil.copyfile(attributes, output / ".gitattributes")
    shutil.copyfile(corrections, output / "metadata/label-corrections.jsonl")
    shutil.copyfile(manifest_path, output / "metadata/split-v2.json")

    buffers: dict[str, list[dict[str, Any]]] = {split: [] for split in SPLITS}
    shard_counts = dict.fromkeys(SPLITS, 0)
    seen: set[str] = set()
    original_row_digests = {}
    original_frame_digests = {}
    total_frames = 0
    def flush(split: str) -> None:
        if not buffers[split]:
            return
        path = output / f"data/apple-vision/{split}/{split}-{shard_counts[split]:05d}.jsonl.gz"
        write_shard(path, buffers[split])
        shard_counts[split] += 1
        buffers[split].clear()

    old_shards = sorted((base / "data/apple-vision").glob("*/*.jsonl.gz"))
    for shard in old_shards:
        with gzip.open(shard, "rt", encoding="utf-8") as stream:
            for line in stream:
                source_row = json.loads(line)
                identity = source_row["video_id"]
                require(identity in original and identity not in seen,
                        "Feature shards contain an unknown or duplicate clip")
                require({key: value for key, value in source_row.items() if key != "frames"}
                        == original[identity], "Feature shard and original clip metadata disagree")
                require(source_row["split"] == shard.parent.name, "Original shard split mismatch")
                require(len(source_row["frames"]) == source_row["frame_count"], "Frame count mismatch")
                seen.add(identity)
                total_frames += len(source_row["frames"])
                unchanged = {key: value for key, value in source_row.items() if key not in {"split", "labels"}}
                original_row_digests[identity] = hashlib.sha256(canonical(unchanged)).hexdigest()
                original_frame_digests[identity] = hashlib.sha256(canonical(source_row["frames"])).hexdigest()
                split = assignments[identity]["split"]
                row = {**source_row, "split": split, "labels": current[identity]["labels"]}
                buffers[split].append(row)
                if len(buffers[split]) == SHARD_RECORDS:
                    flush(split)
    for split in SPLITS:
        flush(split)
    require(seen == original.keys(), "Feature payload membership differs from metadata")
    require(total_frames == expected[1], "Unexpected frame population")
    write_jsonl(output / "metadata/clips.jsonl", [new_metadata[key] for key in sorted(new_metadata)])

    # Fresh readback verifies emitted rows, frame values, metadata joins and coverage.
    readback = set()
    readback_counts = Counter()
    readback_words = defaultdict(Counter)
    readback_frames = 0
    for split in SPLITS:
        for shard in sorted((output / f"data/apple-vision/{split}").glob("*.jsonl.gz")):
            count = 0
            with gzip.open(shard, "rt", encoding="utf-8") as stream:
                for line in stream:
                    row = json.loads(line)
                    identity = row["video_id"]
                    require(identity not in readback, "Duplicate emitted clip")
                    require(row["split"] == split, "Emitted shard split mismatch")
                    require({key: value for key, value in row.items() if key != "frames"}
                            == new_metadata[identity], "Emitted metadata/shard disagreement")
                    unchanged = {key: value for key, value in row.items() if key not in {"split", "labels"}}
                    require(hashlib.sha256(canonical(unchanged)).hexdigest() == original_row_digests[identity],
                            "Repacking changed a source field other than labels/split")
                    require(hashlib.sha256(canonical(row["frames"])).hexdigest() == original_frame_digests[identity],
                            "Repacking changed saved feature frames")
                    readback.add(identity)
                    readback_counts[split] += 1
                    readback_words[word(row)][split] += 1
                    readback_frames += len(row["frames"])
                    count += 1
            require(0 < count <= SHARD_RECORDS, "Invalid emitted shard size")
    require(readback == original.keys() and readback_counts == new_counts
            and readback_words == per_word and readback_frames == total_frames,
            "Fresh readback population or split coverage differs")
    require(keyed(read_jsonl(output / "metadata/clips.jsonl"), "emitted metadata") == new_metadata,
            "Fresh metadata readback differs")

    manifest_digest = sha256(manifest_path)
    summary = {
        "version": 2, "source_revision": manifest["source_revision"],
        "original_feature_revision": ORIGINAL_REVISION, "seed": manifest["seed"],
        "target_percentages": manifest["percentages"], "assignment_sha256": manifest_digest,
        "clips": len(current), "frames": total_frames, "word_labels": len(per_word),
        "splits": dict(new_counts),
        "per_word": [{"word": name, "total": sum(counts.values()),
                      **{split: counts[split] for split in SPLITS}}
                     for name, counts in sorted(per_word.items())],
        "signer_disjoint": "unverified: signer/session identifiers unavailable",
    }
    write_json(output / "metadata/split-v2-summary.json", summary)
    readme, colab = documents(len(current), total_frames, len(per_word), new_counts,
                             manifest, manifest_digest, len(correction_rows), shard_counts, old_counts)
    (output / "README.md").write_text(readme, encoding="utf-8")
    (output / "COLAB.md").write_text(colab, encoding="utf-8")
    schema = json.loads((base / "schema.json").read_text(encoding="utf-8"))
    schema["splits"] = "Frozen word-stratified v2 assignments; see metadata/split-v2.json. Signer and session independence are unverified."
    schema["split_policy"] = {"version": 2, "seed": manifest["seed"],
                              "target_percentages": manifest["percentages"],
                              "source_revision": manifest["source_revision"],
                              "assignment_sha256": manifest_digest}
    write_json(output / "schema.json", schema)
    recovery = (base / "RECOVERY.md").read_text(encoding="utf-8")
    recovery = recovery.replace("# Recover the saved iPad keypoints\n",
        "# Recover the saved iPad keypoints\n\n"
        "The native archives in this version are unchanged original backups. "
        "The accompanying metadata uses the new stratified v2 splits and current corrected labels; "
        "it does not reproduce the original database's split assignments. "
        f"Use original revision `{ORIGINAL_REVISION}` when recovering historical metadata. "
        "Review assignment changes before importing v2 metadata into an existing app.\n", 1)
    (output / "RECOVERY.md").write_text(recovery, encoding="utf-8")

    archives = [relative for relative in original_checksums if relative.startswith("native/")]
    for relative in archives:
        require(sha256(output / relative) == original_checksums[relative], "Native archive changed")
    unchanged_aux = [relative for relative in original_checksums
                     if relative.startswith("metadata/") and relative != "metadata/clips.jsonl"]
    for relative in unchanged_aux:
        require(sha256(output / relative) == original_checksums[relative], "Preserved auxiliary metadata changed")
    report = {
        "version": 2, "source_revision": manifest["source_revision"],
        "original_feature_revision": ORIGINAL_REVISION,
        "source_checksums_sha256": sha256(source_checksums),
        "original_checksums_sha256": sha256(base / "SHA256SUMS.txt"),
        "current_remote_files_changed_from_original": changed_remote,
        "current_auxiliary_files_verified_unchanged_except_clip_metadata_and_correction_overlay": True,
        "original_splits": dict(old_counts), "new_splits": dict(new_counts),
        "correction_rows": len(correction_rows),
        "corrections_by_historical_split": dict(Counter(row["split"] for row in correction_rows.values())),
        "clips": len(current), "frames": total_frames, "word_labels": len(per_word),
        "every_word_in_all_three_splits": True,
        "all_source_fields_other_than_labels_and_split_semantically_unchanged": True,
        "all_frame_arrays_semantically_unchanged": True,
        "unique_clip_ids_and_native_feature_hashes": True,
        "source_video_hashes_available": sum(bool(row.get("source_video_sha256")) for row in current.values()),
        "signer_session_identifiers_available": False,
        "native_archives_unchanged": len(archives),
        "unchanged_auxiliary_metadata": unchanged_aux,
        "fresh_output_readback_verified": True,
        "assignment_sha256": manifest_digest,
        "shards": shard_counts, "gzip_mtime": 0, "max_records_per_shard": SHARD_RECORDS,
        "publication": "Complete staged repository including the unchanged .gitattributes. Delete obsolete data shards only on the new version branch.",
        "prior_model_weights_and_live_demo_not_modified": True,
        "training_or_inference_performed": False,
        "feature_source": "Original checksum-verified local release; current corrected metadata supplies labels. Current remote feature shards were inventoried by checksum, not downloaded.",
    }
    write_json(output / "metadata/repack-report.json", report)
    payload_paths = sorted(path for path in output.rglob("*") if path.is_file())
    (output / "SHA256SUMS.txt").write_text("".join(
        f"{sha256(path)}  {path.relative_to(output).as_posix()}\n" for path in payload_paths), encoding="utf-8")
    checksums = checksum_manifest(output / "SHA256SUMS.txt")
    for relative, digest in checksums.items():
        require(sha256(output / relative) == digest, "Final staged checksum failed")
    return report


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("base", "metadata", "corrections", "manifest", "source-checksums", "attributes", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    args = parser.parse_args()
    try:
        report = repack(base=args.base, metadata=args.metadata, corrections=args.corrections,
                        manifest_path=args.manifest, source_checksums=args.source_checksums,
                        attributes=args.attributes,
                        output=args.output)
    except (RepackError, OSError, KeyError, TypeError, json.JSONDecodeError) as error:
        parser.exit(1, f"Dataset repack failed: {error}\n")
    print(json.dumps({key: report[key] for key in ("clips", "frames", "word_labels",
                      "original_splits", "new_splits", "shards", "assignment_sha256")}, indent=2))


if __name__ == "__main__":
    main()
