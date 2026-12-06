#!/usr/bin/env python3
"""Stage the exact v2 videos and publish a verified Hugging Face branch."""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
import sys
import time
import zlib

from huggingface_hub import CommitOperationAdd, CommitOperationCopy, CommitOperationDelete, HfApi, hf_hub_download
from huggingface_hub.hf_api import RepoFile

from align_videos import VIDEO_REPO, VIDEO_REVISION
from repack import read_jsonl, require, sha256


STAGING = "codex-aligned-v2-staging-20261127"
RELEASE = "aligned-v2"
INDEX_SHA256 = "97aa2c54db273e89b0e1ec507b6b90c78d2e3e489ed8cbe3e638b0df0607b597"
EXPECTED_SPLITS = {"train": 3384, "validation": 486, "test": 387}
COPY_BATCH = 100
UPLOAD_BATCH = 20
LEGACY_MANIFESTS = {"include_train.txt", "include_test.txt", "include_val.txt"}
INHERITED_FILES = {".gitattributes", "zenodo_checksums.json"}


def emit(phase, **values):
    print(json.dumps({"phase": phase, **values}, sort_keys=True), flush=True)


def file_info(path, locator):
    digest = hashlib.sha256()
    size, crc = 0, 0
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            size += len(block)
            crc = zlib.crc32(block, crc)
            digest.update(block)
    require(size == locator["uncompressed_bytes"] and f"{crc:08x}" == locator["crc32"],
            "Local recovered clip failed its official size or CRC check")
    return size, digest.hexdigest()


def rows_for_release(stage, index_path):
    require(sha256(index_path) == INDEX_SHA256, "Expected the verified private v2 alignment index")
    index = {row["video_id"]: row for row in read_jsonl(index_path)}
    rows = json.loads((stage / "operations.json").read_text())
    public_rows = read_jsonl(stage / "release/metadata/video-v2.jsonl")
    require(len(rows) == len(index) == len(public_rows) == 4257, "Release population differs")
    require(len({r["path"] for r in rows}) == len({r["video_id"] for r in rows}) == len(rows),
            "Duplicate release ID or destination")
    require({r["video_id"] for r in rows} == index.keys(), "Release clip membership differs")
    require(Counter(r["split"] for r in rows) == EXPECTED_SPLITS, "Release split counts differ")
    require(Counter(r["source"] for r in rows) == {"mirror": 3652, "archive": 605}, "Release source counts differ")
    require(public_rows == [{k: v for k, v in r.items() if k != "source_path"} for r in rows],
            "Public video manifest differs from requested operations")
    for row in rows:
        keypoint = index[row["video_id"]]
        is_mirror = row["source"] == "mirror"
        extension = "mov" if is_mirror else "mp4"
        require(re.fullmatch(r"[0-9a-f]{64}", row["video_id"]) is not None
                and row["path"] == f"data/{row['split']}/{row['video_id']}.{extension}", "Unexpected destination path")
        require((row["word"], row["split"]) == (keypoint["word"], keypoint["split"]), "V2 word or split differs")
        require(row["source_path"] == keypoint["public_video_path"] and type(row["bytes"]) is int and row["bytes"] > 0,
                "Public source path or size differs")
        require(is_mirror == bool(keypoint["public_video_path"]), "Video source kind differs")
        if not is_mirror:
            require(row["bytes"] == keypoint["official_archive"]["uncompressed_bytes"], "Archive video size differs")
    for split in EXPECTED_SPLITS:
        partition = [r for r in rows if r["split"] == split]
        require(len({r["word"] for r in partition}) == 262, "Sign coverage differs")
        metadata = read_jsonl(stage / f"release/data/{split}/metadata.jsonl")
        require(metadata == [{"file_name": Path(r["path"]).name, "video_id": r["video_id"],
                              "word": r["word"], "split": split} for r in partition], "VideoFolder metadata differs")
    return rows, index


def repo_info(api, revision, token=None):
    info = api.dataset_info(VIDEO_REPO, revision=revision, token=token)
    require(info.id == VIDEO_REPO and not info.private, "Unexpected video repository or visibility")
    return info


def file_tree(api, revision, path=None, token=None):
    return {f.path: f for f in api.list_repo_tree(VIDEO_REPO, path_in_repo=path, repo_type="dataset",
            recursive=True, revision=revision, token=token) if isinstance(f, RepoFile)}


def read_video_pointer(file):
    require(file.lfs is not None and file.lfs.size == file.size
            and re.fullmatch(r"[0-9a-f]{64}", file.lfs.sha256) is not None, "Expected a reusable video object")
    return file.size, file.lfs.sha256


def matches_local(file, path):
    if file is None or file.size != path.stat().st_size:
        return False
    if file.lfs:
        return file.lfs.sha256 == sha256(path)
    data = path.read_bytes()
    return file.blob_id == hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def commit(api, parent, operations, message):
    result = api.create_commit(VIDEO_REPO, repo_type="dataset", revision=STAGING,
                               parent_commit=parent, operations=operations, commit_message=message, num_threads=4)
    return result.oid


def run(args):
    rows, index = rows_for_release(args.stage, args.index)
    api = HfApi()
    require(api.whoami()["name"] == "spsarolkar", "Unexpected active Hugging Face account")
    require(repo_info(api, "main", token=False).sha == VIDEO_REVISION, "Public mirror main has advanced")
    base = file_tree(api, VIDEO_REVISION, token=False)
    mirror = [r for r in rows if r["source"] == "mirror"]
    archive = [r for r in rows if r["source"] == "archive"]
    pointers = {}
    for row in mirror:
        size, digest = read_video_pointer(base[row["source_path"]])
        require(size == row["bytes"], "Pinned mirror video size differs")
        pointers[row["path"]] = (size, digest)
    names = {b.name for b in api.list_repo_refs(VIDEO_REPO, repo_type="dataset").branches}
    published = RELEASE in names
    if not published and STAGING not in names:
        api.create_branch(VIDEO_REPO, repo_type="dataset", branch=STAGING, revision=VIDEO_REVISION)
    head = repo_info(api, RELEASE if published else STAGING).sha
    current = file_tree(api, head)
    prior = [r for r in mirror if r["path"] in current]
    for row in prior:
        require(read_video_pointer(current[row["path"]]) == pointers[row["path"]], "Staged mirror video differs")
    todo = [r for r in mirror if r["path"] not in current]
    require(not published or not todo, "The existing release lacks expected mirror videos")
    for i in range(0, len(todo), COPY_BATCH):
        batch = todo[i:i + COPY_BATCH]
        head = commit(api, head, [CommitOperationCopy(src_path_in_repo=r["source_path"], path_in_repo=r["path"],
                      src_revision=VIDEO_REVISION) for r in batch], f"Copy aligned existing videos {len(prior) + i + 1}–{len(prior) + i + len(batch)}")
        emit("copying", copied=len(prior) + i + len(batch), total=len(mirror), head=head)
    if args.copy_only:
        emit("copies_ready", copied=len(mirror), head=head)
        return

    archive.sort(key=lambda r: (r["split"] != "test", r["split"] != "validation", r["video_id"]))
    uploaded = {r["path"] for r in archive if r["path"] in current}
    require(not published or len(uploaded) == len(archive), "The existing release lacks recovered videos")
    previous = len(uploaded)
    while len(uploaded) < len(archive):
        pending = [r for r in archive if r["path"] not in uploaded]
        ready = [r for r in pending if (args.recovered / f"{r['video_id']}.mp4").is_file()]
        if len(ready) < min(UPLOAD_BATCH, len(pending)):
            time.sleep(8)
            continue
        batch = ready[:UPLOAD_BATCH]
        ops = []
        for row in batch:
            local = args.recovered / f"{row['video_id']}.mp4"
            pointers[row["path"]] = file_info(local, index[row["video_id"]]["official_archive"])
            ops.append(CommitOperationAdd(path_in_repo=row["path"], path_or_fileobj=local))
        head = commit(api, head, ops, f"Upload recovered aligned clips {len(uploaded) + 1}–{len(uploaded) + len(batch)}")
        uploaded.update(r["path"] for r in batch)
        emit("uploading", uploaded=len(uploaded), total=len(archive), head=head)
    if previous:
        for row in archive:
            if row["path"] not in pointers:
                pointers[row["path"]] = file_info(args.recovered / f"{row['video_id']}.mp4",
                                                   index[row["video_id"]]["official_archive"])

    # Reconcile every video before replacing the inherited card or exposing the release ref.
    current = file_tree(api, head)
    media = {name: f for name, f in current.items() if name.startswith("data/") and Path(name).suffix in {".mov", ".mp4"}}
    require(media.keys() == pointers.keys(), "Staging video paths differ from the frozen assignments")
    for path, file in media.items():
        require(read_video_pointer(file) == pointers[path], "A staged video size or SHA-256 differs")
    split_by_hash = defaultdict(set)
    for row in rows:
        split_by_hash[pointers[row["path"]][1]].add(row["split"])
    cross_split_hashes = sum(len(splits) > 1 for splits in split_by_hash.values())
    require(cross_split_hashes == 0, "Identical video bytes appear across v2 splits; review before publication")
    emit("all_video_objects_verified", total=len(media), bytes=sum(size for size, _ in pointers.values()),
         identical_content_cross_split=cross_split_hashes)

    release_root = args.stage / "release"
    metadata_paths = {p.relative_to(release_root).as_posix(): p for p in release_root.rglob("*")
                      if p.is_file() and p != release_root / "SHA256SUMS.txt"}
    require(set(metadata_paths) == {"README.md", "metadata/video-v2.jsonl", "metadata/video-v2-summary.json",
            "data/train/metadata.jsonl", "data/validation/metadata.jsonl", "data/test/metadata.jsonl"},
            "Unexpected release metadata files")
    sums = release_root / "SHA256SUMS.txt"
    hashes = {name: digest for name, (_, digest) in pointers.items()}
    hashes.update({name: sha256(path) for name, path in metadata_paths.items()})
    sums.write_text("".join(f"{digest}  {name}\n" for name, digest in sorted(hashes.items())), encoding="utf-8")
    metadata_paths["SHA256SUMS.txt"] = sums
    ops = [CommitOperationAdd(path_in_repo=name, path_or_fileobj=path) for name, path in metadata_paths.items()
           if not matches_local(current.get(name), path)]
    if any(path.startswith("videos/") for path in current):
        ops.append(CommitOperationDelete(path_in_repo="videos", is_folder=True))
    ops.extend(CommitOperationDelete(path_in_repo=path) for path in current if path in LEGACY_MANIFESTS)
    require(not published or not ops, "The existing release metadata differs from the verified local stage")
    if ops:
        head = commit(api, head, ops, "Publish the complete aligned v2 dataset layout and attribution")
    tree = file_tree(api, head)
    require(set(tree) == set(pointers) | set(metadata_paths) | INHERITED_FILES, "Unexpected final file tree")
    require(tree["zenodo_checksums.json"].blob_id == base["zenodo_checksums.json"].blob_id,
            "The original archive checksum record differs")
    # Hub copy operations append LFS attributes for new mirror paths.
    original_attributes = Path(hf_hub_download(VIDEO_REPO, ".gitattributes", revision=VIDEO_REVISION,
        repo_type="dataset", token=False, local_dir=args.verify_dir / VIDEO_REVISION)).read_text().splitlines()
    final_attributes = Path(hf_hub_download(VIDEO_REPO, ".gitattributes", revision=head,
        repo_type="dataset", token=False, local_dir=args.verify_dir / head, force_download=True)).read_text().splitlines()
    added_attributes = [f"{row['path']} filter=lfs diff=lfs merge=lfs -text" for row in mirror]
    require(final_attributes[:len(original_attributes)] == original_attributes
            and sorted(final_attributes[len(original_attributes):]) == sorted(added_attributes),
            "Unexpected changes in Hugging Face LFS attributes")
    for path, expected in pointers.items():
        require(read_video_pointer(tree[path]) == expected, "A final video object differs")
    verify_dir = args.verify_dir / head
    for name, path in metadata_paths.items():
        downloaded = hf_hub_download(VIDEO_REPO, name, revision=head, repo_type="dataset", token=False,
                                     local_dir=verify_dir, force_download=True)
        require(sha256(Path(downloaded)) == sha256(path), "Published metadata checksum differs")

    if RELEASE not in names:
        api.create_branch(VIDEO_REPO, repo_type="dataset", branch=RELEASE, revision=head)
    require(repo_info(api, RELEASE, token=False).sha == head, "Public aligned branch does not resolve to verified stage")
    require(repo_info(api, "main", token=False).sha == VIDEO_REVISION, "Public mirror main has changed")
    receipt = {"repository": VIDEO_REPO, "branch": RELEASE, "revision": head, "source_revision": VIDEO_REVISION,
               "verified_video_objects": len(pointers), "verified_metadata_files": len(metadata_paths),
               "mirror_objects_reused": len(mirror), "recovered_videos_uploaded": len(archive),
               "distinct_video_hashes": len(split_by_hash), "cross_split_duplicate_hashes": cross_split_hashes,
               "splits": EXPECTED_SPLITS, "checksums_sha256": sha256(sums)}
    args.receipt.write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    emit("published_verified", **receipt)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("stage", "index", "recovered", "verify-dir", "receipt"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--copy-only", action="store_true")
    args = parser.parse_args()
    try:
        run(args)
    except Exception as error:
        # Avoid printing signed URLs or the content of Hub auth errors.
        safe = re.sub(r"(?:https?://|hf_)[^\s]+", "[redacted]", str(error))
        emit("failed", error_type=type(error).__name__, detail=safe[:480])
        sys.exit(1)


if __name__ == "__main__":
    main()
