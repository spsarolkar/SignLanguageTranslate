import unittest
from urllib.parse import quote

from align_videos import VIDEO_REPO, VIDEO_REVISION
from prepare_video_v2 import build_operations
from repack import RepackError


class PrepareVideoV2Tests(unittest.TestCase):
    def setUp(self):
        self.mirror_id = "1" * 64
        self.archive_id = "2" * 64
        self.mirror = "videos/train/Animals/1. Dog/MVI_3030.MOV"
        self.assignments = {
            self.mirror_id: {"word": "dog", "split": "test"},
            self.archive_id: {"word": "dog", "split": "train"},
        }
        self.alignment = {
            self.mirror_id: {**self.assignments[self.mirror_id], "public_video_path": self.mirror,
                             "public_video_url": f"https://huggingface.co/datasets/{VIDEO_REPO}/resolve/{VIDEO_REVISION}/{quote(self.mirror)}",
                             "official_archive": None},
            self.archive_id: {**self.assignments[self.archive_id], "public_video_path": None,
                              "public_video_url": None,
                              "official_archive": {"member_path": "Animals/1. Dog/clip.MP4", "uncompressed_bytes": 321}},
        }
        self.inventory = {"revision": VIDEO_REVISION, "paths": [self.mirror], "sizes": {self.mirror: 123}}

    def test_destination_uses_frozen_split_and_preserves_bytes(self):
        mirror, archive = build_operations(self.assignments, self.alignment, self.inventory)
        self.assertEqual(mirror["path"], f"data/test/{self.mirror_id}.mov")
        self.assertEqual((mirror["source"], mirror["source_path"], mirror["bytes"]), ("mirror", self.mirror, 123))
        self.assertEqual(archive["path"], f"data/train/{self.archive_id}.mp4")
        self.assertEqual((archive["source"], archive["source_path"], archive["bytes"]), ("archive", None, 321))

    def test_rejects_shifted_split(self):
        self.alignment[self.mirror_id]["split"] = "train"
        with self.assertRaisesRegex(RepackError, "differs from the frozen split"):
            build_operations(self.assignments, self.alignment, self.inventory)

    def test_rejects_mirror_reuse_across_splits(self):
        self.alignment[self.archive_id] = {**self.alignment[self.mirror_id], "split": "train"}
        with self.assertRaisesRegex(RepackError, "repeated mirror source"):
            build_operations(self.assignments, self.alignment, self.inventory)


if __name__ == "__main__":
    unittest.main()
