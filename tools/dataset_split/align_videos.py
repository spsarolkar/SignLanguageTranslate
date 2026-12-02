#!/usr/bin/env python3
"""Join the frozen v2 keypoints to public video paths using metadata only."""

import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re
from urllib.parse import quote

from repack import SPLITS, keyed, read_jsonl, require, sha256, word, write_json, write_jsonl


VIDEO_REPO = "spsarolkar/AI4Bharat-INCLUDE-dataset"
KEYPOINT_REPO = "spsarolkar/AI4Bharat-INCLUDE-keypoints"
KEYPOINT_REVISION = "94e40d1d22ff9df69fe8382812959f0dd8d607e1"
VIDEO_REVISION = "d12293ab05cb5dc2cb6a342c364132a18adc49c9"
ASSIGNMENT_SHA256 = "990d520f82dae9cee570a0bc17b39bac7ba0e6eaacafbd5aca6fc43a942a81ba"
OFFICIAL_ARCHIVE = re.compile(r"https://zenodo\.org/api/records/4010759/files/[^/?#]+\.zip/content")


def source_class(label):
    return re.sub(r"^\s*\d+[.\s]*", "", label).strip()


def source_key(path, *, public):
    parts = path.split("/")
    require(all(part and part not in {".", ".."} for part in parts), "Invalid source path")
    if public:
        require(parts[:1] == ["videos"] and len(parts) in {5, 6}, "Invalid public path")
        require(parts[1] in {"train", "val", "test"}, "Invalid public folder split")
        require(len(parts) == 5 or parts[4].lower() == "extra", "Unexpected nested video folder")
        category, label = parts[2:4]
    else:
        require(parts[:1] == ["INCLUDE"] and len(parts) == 4, "Invalid keypoint source path")
        category, label = parts[1:3]
    label = source_class(label)
    require(bool(label), "Empty source class")
    return category, label, parts[-1]


def validate_locator(locator, clip):
    require(bool(OFFICIAL_ARCHIVE.fullmatch(locator["archive_url"])), "Invalid official archive URL")
    archive_name = locator["archive_url"].split("/")[-2]
    archive_category = re.fullmatch(r"(.+)_\d+of\d+\.zip", archive_name)
    parts = locator["member_path"].split("/")
    require(archive_category is not None and len(parts) >= 2, "Invalid official archive member path")
    label_index = -3 if parts[-2].casefold() == "extra" else -2
    require(len(parts) >= -label_index, "Invalid official archive class folder")
    expected = source_key(clip["source_video_path"], public=False)
    actual = (archive_category[1], source_class(parts[label_index]), parts[-1])
    require(tuple(s.casefold() for s in actual) == tuple(s.casefold() for s in expected),
            "Official archive member does not match the keypoint source")
    require(locator["uncompressed_bytes"] == clip["source_video_bytes"], "Official video size mismatch")
    require(bool(re.fullmatch(r"[0-9a-f]{8}", locator["crc32"])), "Invalid archive member CRC")
    require(locator["compression_method"] in {0, 8}, "Unsupported ZIP compression method")
    for field in ("local_header_offset", "compressed_bytes"):
        require(type(locator[field]) is int and locator[field] >= 0, "Invalid archive offset or size")
    require(type(locator["archive_bytes"]) is int and locator["archive_bytes"] > 0
            and locator["local_header_offset"] + 30 + locator["compressed_bytes"] <= locator["archive_bytes"],
            "Archive member is outside its source archive")
    return {field: value for field, value in locator.items() if field != "video_id"}


def align(clips, assignments, paths, sizes, locators, revision):
    require(bool(re.fullmatch(r"[0-9a-f]{40}", revision)), "Expected a full video revision")
    require(clips.keys() == assignments.keys() and bool(clips), "Clip and assignment IDs differ")
    require(set(paths) == sizes.keys(), "Public file sizes and inventory differ")
    by_source = {}
    for path in paths:
        key = source_key(path, public=True)
        require(key not in by_source, "Ambiguous public video identity")
        by_source[key] = path

    rows = []
    seen_sources = set()
    matched = set()
    by_split = defaultdict(list)
    for identity, clip in sorted(clips.items()):
        assignment = assignments[identity]
        require(clip["dataset"] == "INCLUDE", "Expected INCLUDE keypoint records")
        path = clip["source_video_path"]
        expected_id = hashlib.sha256(f"{clip['dataset']}\0{path}".encode()).hexdigest()
        require(identity == expected_id, "Clip identity does not match source path")
        require(clip["split"] == assignment["split"] and clip["split"] in SPLITS, "V2 split mismatch")
        require(word(clip) == assignment["word"], "V2 label mismatch")
        key = source_key(path, public=False)
        require(key not in seen_sources, "Ambiguous keypoint source identity")
        seen_sources.add(key)
        video = by_source.get(key)
        archive = None
        if video is not None:
            require(sizes[video] == clip["source_video_bytes"], "Public video size mismatch")
            matched.add(video)
        elif identity in locators:
            archive = validate_locator(locators[identity], clip)
        url = f"https://huggingface.co/datasets/{VIDEO_REPO}/resolve/{revision}/{quote(video)}" if video else None
        row = {"video_id": identity, "split": clip["split"], "word": assignment["word"],
               "public_video_path": video, "public_video_url": url, "official_archive": archive}
        rows.append(row)
        by_split[row["split"]].append(row)

    archived_ids = {row["video_id"] for row in rows if row["official_archive"] is not None}
    missing_ids = {row["video_id"] for row in rows if row["public_video_path"] is None}
    require(archived_ids == missing_ids == locators.keys(), "Archive locators must cover exactly the unmirrored clips")
    counts = {}
    for split in SPLITS:
        partition = by_split[split]
        available = [row for row in partition if row["public_video_path"] is not None]
        words = {row["word"] for row in partition}
        paired_words = {row["word"] for row in available}
        counts[split] = {"clips": len(partition), "clips_with_video": len(available),
                         "clips_without_video": len(partition) - len(available),
                         "signs": len(words), "signs_with_video": len(paired_words),
                         "signs_without_video": sorted(words - paired_words)}
    return rows, {"keypoint_clips": len(rows), "public_video_files": len(paths),
                  "matched": len(matched), "official_archive_clips": len(archived_ids),
                  "official_archive_compressed_bytes": sum(row["compressed_bytes"] for row in locators.values()),
                  "located_source_videos": len(matched) + len(archived_ids),
                  "public_only": len(paths) - len(matched), "splits": counts}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("clips", "manifest", "inventory", "official-locators", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    args = parser.parse_args()
    require(sha256(args.manifest) == ASSIGNMENT_SHA256, "Expected the published v2 assignment manifest")
    manifest = json.loads(args.manifest.read_text())
    inventory = json.loads(args.inventory.read_text())
    require(inventory["revision"] == VIDEO_REVISION, "Expected the verified public video revision")
    clips = keyed(read_jsonl(args.clips), "keypoint")
    assignments = keyed(manifest["assignments"], "assignment")
    locators = keyed(read_jsonl(args.official_locators), "official locator")
    rows, summary = align(clips, assignments, inventory["paths"], inventory["sizes"], locators,
                          inventory["revision"])
    summary.update(version=1, keypoint_repository=KEYPOINT_REPO, keypoint_revision=KEYPOINT_REVISION,
                   assignment_sha256=ASSIGNMENT_SHA256, video_repository=VIDEO_REPO,
                   video_revision=VIDEO_REVISION, video_inventory_sha256=sha256(args.inventory),
                   official_locator_sha256=sha256(args.official_locators),
                   match_basis="Source category, class with numeric prefix stripped, filename and recorded byte count. Official archive names are matched case-insensitively.")
    args.output.mkdir(parents=True, exist_ok=False)
    index_path = args.output / "metadata/video-alignment-v2.jsonl"
    write_jsonl(index_path, rows)
    summary["index_sha256"] = sha256(index_path)
    write_json(args.output / "metadata/video-alignment-v2-summary.json", summary)
    print(json.dumps({"matched": summary["matched"], "official_archive_clips": summary["official_archive_clips"],
                      "public_only": summary["public_only"], "index_sha256": summary["index_sha256"]}))


if __name__ == "__main__":
    main()
