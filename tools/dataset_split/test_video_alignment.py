import hashlib
import io
import unittest
import zipfile

from align_videos import align
from fetch_archive_clip import extract
from repack import RepackError


ARCHIVE = "https://zenodo.org/api/records/4010759/files/Animals_1of2.zip/content"


def zip_fixture():
    clip = b"example video bytes"
    buffer = io.BytesIO()
    name = "Animals/1. Dog/Archive.MP4"
    with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        archive.writestr(name, clip)
        member = archive.getinfo(name)
    blob = buffer.getvalue()
    locator = {"archive_url": ARCHIVE, "member_path": name, "archive_bytes": len(blob),
               "local_header_offset": member.header_offset, "compression_method": member.compress_type,
               "uncompressed_bytes": member.file_size, "compressed_bytes": member.compress_size,
               "crc32": f"{member.CRC:08x}"}
    return clip, blob, locator


class VideoAlignmentTests(unittest.TestCase):
    def test_archive_extraction_reads_only_member_ranges_and_checks_crc(self):
        expected, blob, locator = zip_fixture()
        requests = []

        def reader(_, offset, count):
            requests.append((offset, count))
            return blob[offset:offset + count]

        self.assertEqual(extract(locator, reader), expected)
        self.assertEqual(requests[-1][1], locator["compressed_bytes"])
        self.assertLess(sum(count for _, count in requests), len(blob))
        with self.assertRaisesRegex(RepackError, "CRC"):
            extract({**locator, "crc32": "00000000"}, reader)

    def test_alignment_uses_frozen_split_and_corrected_word(self):
        payload, _, locator = zip_fixture()
        clips, assignments = {}, {}
        for filename, split in (("Mirror.MOV", "test"), ("Archive.MP4", "validation")):
            path = "INCLUDE/Animals/1. Dog/" + filename
            identity = hashlib.sha256(f"INCLUDE\0{path}".encode()).hexdigest()
            clips[identity] = {"dataset": "INCLUDE", "source_video_path": path,
                               "source_video_bytes": len(payload), "split": split,
                               "labels": [{"type": "category", "name": "Animals"}, {"type": "word", "name": "Cat"}]}
            assignments[identity] = {"split": split, "word": "Cat"}
            if filename == "Archive.MP4":
                locator["video_id"] = identity
        mirror = "videos/train/Animals/1. Dog/Extra/Mirror.MOV"
        locators = {locator["video_id"]: locator}
        rows, summary = align(clips, assignments, [mirror], {mirror: len(payload)}, locators, "a" * 40)
        match = next(row for row in rows if row["public_video_path"])
        self.assertEqual((match["split"], match["word"]), ("test", "Cat"))
        self.assertEqual(summary["located_source_videos"], 2)
        self.assertEqual(summary["splits"]["validation"]["clips_without_video"], 1)
        with self.assertRaisesRegex(RepackError, "locators must cover"):
            align(clips, assignments, [mirror], {mirror: len(payload)}, {}, "a" * 40)


if __name__ == "__main__":
    unittest.main()
