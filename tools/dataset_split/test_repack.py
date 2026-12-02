"""Preservation and rejection tests using a tiny synthetic corpus."""

import gzip
import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


SPEC = importlib.util.spec_from_file_location("repack", Path(__file__).with_name("repack.py"))
repack = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(repack)


class RepackTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="slt-repack-test-")
        self.root = Path(self.temp.name)
        self.base = self.root / "base"
        self.base.mkdir()
        self.metadata = self.root / "metadata.jsonl"
        self.corrections = self.root / "corrections.jsonl"
        self.manifest = self.root / "manifest.json"
        self.source_checksums = self.root / "source-checksums.txt"
        self.attributes = self.root / "attributes"
        self.attributes.write_text("*.gz filter=lfs diff=lfs merge=lfs -text\n")
        self.original = []
        for index in range(8):
            name = "A" if index < 4 else "B"
            self.original.append({
                "video_id": hashlib.sha256(f"clip-{index}".encode()).hexdigest(),
                "dataset": "INCLUDE", "source_video_path": f"INCLUDE/Category/{name}/clip-{index}.MOV",
                "original_filename": f"clip-{index}.MOV", "source_video_sha256": None,
                "source_video_bytes": 100, "duration_s": 1.0, "split": "train",
                "labels": [{"name": "Category", "type": "category"}, {"name": name, "type": "word"}],
                "extractor": "AppleVision", "extractor_revision": None,
                "native_format_version": 1, "native_feature_path": f"Features/{index}.json",
                "native_feature_sha256": hashlib.sha256(f"feature-{index}".encode()).hexdigest(),
                "frame_count": 1,
            })
        repack.write_jsonl(self.base / "metadata/clips.jsonl", self.original)
        feature_rows = [{**row, "frames": [{"frame_index": 0, "timestamp_s": 0.0,
            "source_model": "AppleVision", "body": [{"id": "body", "x": -0.1, "y": 1.1,
            "z": None, "confidence": 0.8}], "left_hand": None, "right_hand": []}]}
            for row in self.original]
        repack.write_shard(self.base / "data/apple-vision/train/train-00000.jsonl.gz", feature_rows)
        for name in ["README.md", "COLAB.md"]:
            (self.base / name).write_text("Original release\n")
        (self.base / "RECOVERY.md").write_text("# Recover the saved iPad keypoints\n\nOriginal backup.\n")
        repack.write_json(self.base / "schema.json", {"version": 1, "splits": "Original"})
        for name in ["vocabulary.json", "quality-summary.json", "native-files.json"]:
            repack.write_json(self.base / "metadata" / name, {"preserve": name})
        archive = self.base / "native/apple-vision/category.tar.gz"
        archive.parent.mkdir(parents=True)
        archive.write_bytes(b"unchanged native archive fixture")
        files = sorted(p for p in self.base.rglob("*") if p.is_file())
        self.base_digests = {p.relative_to(self.base).as_posix(): repack.sha256(p) for p in files}
        self.write_checksums(self.base / "SHA256SUMS.txt", self.base_digests)
        corrected = [{**row, "labels": [dict(label) for label in row["labels"]]}
                     for row in self.original]
        corrected[0]["labels"][1] = {"name": "B", "type": "word"}
        self.corrected = corrected
        repack.write_jsonl(self.metadata, corrected)
        repack.write_jsonl(self.corrections, [{
            "video_id": corrected[0]["video_id"], "base_revision": repack.ORIGINAL_REVISION,
            "split": "train", "source_video_path": corrected[0]["source_video_path"],
            "native_feature_sha256": corrected[0]["native_feature_sha256"],
            "original_word": self.original[0]["labels"][1], "corrected_word": corrected[0]["labels"][1],
        }])
        assignments = []
        for label in ["A", "B"]:
            matches = sorted((row for row in corrected if repack.word(row) == label), key=lambda r: r["video_id"])
            for index, row in enumerate(matches):
                assignments.append({"video_id": row["video_id"], "word": label,
                    "split": "validation" if index == 0 else "test" if index == 1 else "train"})
        self.manifest_data = {"version": 2, "source_revision": "a" * 40, "seed": 20261127,
            "percentages": {"train": 80, "validation": 10, "test": 10},
            "assignments": sorted(assignments, key=lambda r: r["video_id"])}
        repack.write_json(self.manifest, self.manifest_data)
        self.current_digests = {**self.base_digests,
            "metadata/clips.jsonl": repack.sha256(self.metadata),
            "metadata/label-corrections.jsonl": repack.sha256(self.corrections)}
        self.write_checksums(self.source_checksums, self.current_digests)

    def tearDown(self):
        self.temp.cleanup()

    @staticmethod
    def write_checksums(path, digests):
        path.write_text("".join(f"{digest}  {name}\n" for name, digest in sorted(digests.items())))

    def run_repack(self, directory="output"):
        return repack.repack(base=self.base, metadata=self.metadata, corrections=self.corrections,
            manifest_path=self.manifest, source_checksums=self.source_checksums,
            attributes=self.attributes, output=self.root / directory, expected=(8, 8, 2))

    def test_repack_preserves_features_and_native_bytes_and_applies_labels(self):
        report = self.run_repack()
        self.assertEqual(report["new_splits"], {"train": 4, "validation": 2, "test": 2})
        self.assertEqual(report["correction_rows"], 1)
        self.assertTrue(report["all_frame_arrays_semantically_unchanged"])
        self.assertEqual((self.root / "output/native/apple-vision/category.tar.gz").read_bytes(),
                         (self.base / "native/apple-vision/category.tar.gz").read_bytes())
        emitted = repack.keyed(repack.read_jsonl(self.root / "output/metadata/clips.jsonl"), "output")
        self.assertEqual(repack.word(emitted[self.original[0]["video_id"]]), "B")
        for path in (self.root / "output/data").rglob("*.jsonl.gz"):
            with gzip.open(path, "rt") as stream:
                for line in stream:
                    row = json.loads(line)
                    self.assertEqual(row["frames"][0]["body"][0]["x"], -0.1)
                    self.assertIsNone(row["frames"][0]["left_hand"])
                    self.assertEqual(row["frames"][0]["right_hand"], [])

    def test_output_is_byte_reproducible(self):
        self.run_repack("one")
        self.run_repack("two")
        first = repack.checksum_manifest(self.root / "one/SHA256SUMS.txt")
        second = repack.checksum_manifest(self.root / "two/SHA256SUMS.txt")
        self.assertEqual(first, second)
        self.assertEqual(repack.sha256(self.root / "one/SHA256SUMS.txt"),
                         repack.sha256(self.root / "two/SHA256SUMS.txt"))

    def test_rejects_incomplete_assignment_membership(self):
        self.manifest_data["assignments"].pop()
        repack.write_json(self.manifest, self.manifest_data)
        with self.assertRaisesRegex(repack.RepackError, "identical one-to-one"):
            self.run_repack()
        self.assertFalse((self.root / "output").exists())

    def test_rejects_modified_original_payload(self):
        (self.base / "native/apple-vision/category.tar.gz").write_bytes(b"changed")
        with self.assertRaisesRegex(repack.RepackError, "Original release checksum failed"):
            self.run_repack()

    def test_rejects_unreviewed_current_auxiliary_change(self):
        self.current_digests["metadata/quality-summary.json"] = "b" * 64
        self.write_checksums(self.source_checksums, self.current_digests)
        with self.assertRaisesRegex(repack.RepackError, "Changed auxiliary file"):
            self.run_repack()

    def test_rejects_source_metadata_change_beyond_labels(self):
        self.corrected[0]["duration_s"] = 2.0
        repack.write_jsonl(self.metadata, self.corrected)
        self.current_digests["metadata/clips.jsonl"] = repack.sha256(self.metadata)
        self.write_checksums(self.source_checksums, self.current_digests)
        with self.assertRaisesRegex(repack.RepackError, "more than documented labels"):
            self.run_repack()

    def test_rejects_incomplete_class_coverage(self):
        for row in self.manifest_data["assignments"]:
            if row["word"] == "A":
                row["split"] = "train"
        repack.write_json(self.manifest, self.manifest_data)
        with self.assertRaisesRegex(repack.RepackError, "Every word"):
            self.run_repack()

    def test_rejects_stale_word_and_nonempty_output(self):
        self.manifest_data["assignments"][0]["word"] = "outdated"
        repack.write_json(self.manifest, self.manifest_data)
        with self.assertRaisesRegex(repack.RepackError, "outdated/corrupt"):
            self.run_repack()
        out = self.root / "output"
        out.mkdir()
        (out / "keep.txt").write_text("untouched")
        with self.assertRaisesRegex(repack.RepackError, "new or empty"):
            self.run_repack()
        self.assertEqual((out / "keep.txt").read_text(), "untouched")


if __name__ == "__main__":
    unittest.main()
