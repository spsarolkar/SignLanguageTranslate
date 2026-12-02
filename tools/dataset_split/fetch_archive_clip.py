#!/usr/bin/env python3
"""Read one official INCLUDE ZIP member using bounded HTTP ranges."""

import argparse
from pathlib import Path
import struct
from urllib.request import Request, urlopen
import zlib

from align_videos import OFFICIAL_ARCHIVE
from repack import read_jsonl, require


LOCAL_HEADER = struct.Struct("<4s5H3I2H")
MAX_MEMBER_BYTES = 128 * 1024 * 1024


def read_range(locator, start, size):
    archive_bytes = locator["archive_bytes"]
    require(0 < size <= MAX_MEMBER_BYTES and 0 <= start <= archive_bytes - size,
            "Requested range is outside the archive or exceeds the member limit")
    end = start + size - 1
    headers = {"Range": f"bytes={start}-{end}", "Accept-Encoding": "identity"}
    if locator.get("archive_etag"):
        headers["If-Match"] = locator["archive_etag"]
    with urlopen(Request(locator["archive_url"], headers=headers), timeout=60) as response:
        require(response.status == 206 and response.headers.get("Content-Range") == f"bytes {start}-{end}/{archive_bytes}",
                "The server did not return the exact requested byte range")
        data = response.read(size + 1)
    require(len(data) == size, "Archive range length differs from the request")
    return data


def extract(locator, reader=read_range):
    url = locator["archive_url"]
    require(bool(OFFICIAL_ARCHIVE.fullmatch(url)), "Expected an official INCLUDE archive URL")
    offset = locator["local_header_offset"]
    fields = LOCAL_HEADER.unpack(reader(locator, offset, LOCAL_HEADER.size))
    signature, _, flags, method, _, _, _, _, _, name_size, extra_size = fields
    require(signature == b"PK\x03\x04" and not flags & 1, "Invalid or encrypted local ZIP member")
    require(method in {0, 8} and method == locator["compression_method"], "ZIP compression method differs")
    body_start = offset + LOCAL_HEADER.size
    member_name = reader(locator, body_start, name_size).decode("utf-8" if flags & 0x800 else "cp437")
    require(member_name == locator["member_path"], "Local ZIP member name differs")
    expected_size = locator["uncompressed_bytes"]
    require(0 < expected_size <= MAX_MEMBER_BYTES, "Uncompressed member exceeds the size limit")
    compressed = reader(locator, body_start + name_size + extra_size, locator["compressed_bytes"])
    if method == 8:
        inflater = zlib.decompressobj(-zlib.MAX_WBITS)
        data = inflater.decompress(compressed, expected_size + 1)
        require(inflater.eof and not inflater.unused_data, "Invalid or incomplete DEFLATE member")
    else:
        data = compressed
    require(len(data) == expected_size, "Video byte count differs")
    require(f"{zlib.crc32(data):08x}" == locator["crc32"], "Video CRC differs")
    return data


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--index", type=Path, required=True)
    parser.add_argument("--video-id", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    rows = [row for row in read_jsonl(args.index) if row["video_id"] == args.video_id]
    require(len(rows) == 1 and rows[0]["official_archive"] is not None, "Expected one archive-backed clip")
    require(not args.output.exists(), "Choose a new output file")
    data = extract(rows[0]["official_archive"])
    with args.output.open("xb") as output:
        output.write(data)
    print(f"Verified and extracted {len(data):,} video bytes.")


if __name__ == "__main__":
    main()
