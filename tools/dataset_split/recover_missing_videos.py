#!/usr/bin/env python3
"""Resume an exact, checksum-pinned recovery of the 605 INCLUDE v2 archive members."""

import argparse
from collections import Counter
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from email.utils import parsedate_to_datetime
import fcntl
import hashlib
from http.client import IncompleteRead, RemoteDisconnected
import json
import os
from pathlib import Path
import random
import re
import shutil
import signal
import tempfile
from threading import Event, Lock
import time
from urllib.error import HTTPError, URLError
import zlib

from fetch_archive_clip import LOCAL_HEADER, MAX_MEMBER_BYTES, extract, read_range
from align_videos import OFFICIAL_ARCHIVE
from repack import RepackError


INDEX_SHA256 = "97aa2c54db273e89b0e1ec507b6b90c78d2e3e489ed8cbe3e638b0df0607b597"
EXPECTED_COUNTS = {"train": 461, "validation": 90, "test": 54}
TRANSIENT_HTTP = {408, 425, 429, 500, 502, 503, 504}
SPLIT_PRIORITY = {"test": 0, "validation": 1, "train": 2}
RANGE_TRANSPORT_ERRORS = {
    "The server did not return the exact requested byte range",
    "Archive range length differs from the request",
}
INTEGRITY_ERRORS = {
    "Invalid or encrypted local ZIP member", "ZIP compression method differs",
    "Local ZIP member name differs", "Invalid or incomplete DEFLATE member",
    "Video byte count differs", "Video CRC differs",
}
RANGE_REQUESTS_PER_MINUTE = 50


class RangeStartGate:
    def __init__(self):
        self.lock = Lock()
        self.next_start = 0.0

    def start(self):
        while True:
            with self.lock:
                now = time.monotonic()
                delay = self.next_start - now
                if delay <= 0:
                    self.next_start = now + 60 / RANGE_REQUESTS_PER_MINUTE
                    return
            time.sleep(delay)

    def pause(self, seconds):
        with self.lock:
            self.next_start = max(self.next_start, time.monotonic() + seconds)


range_start_gate = RangeStartGate()


def paced_read(locator, offset, size):
    range_start_gate.start()
    return read_range(locator, offset, size)


def targets(index):
    data = index.read_bytes()
    if hashlib.sha256(data).hexdigest() != INDEX_SHA256:
        raise ValueError("Alignment index SHA-256 differs from the frozen revision")
    rows = [json.loads(line) for line in data.splitlines() if line.strip()]
    identities = {row["video_id"] for row in rows}
    if len(rows) != 4257 or len(identities) != len(rows):
        raise ValueError("Alignment index has unexpected or duplicate clip identities")
    expected = [row for row in rows if row["official_archive"] is not None]
    if Counter(row["split"] for row in expected) != EXPECTED_COUNTS:
        raise ValueError("Unexpected archive recovery membership")
    for row in expected:
        locator = row["official_archive"]
        if not all((
            re.fullmatch(r"[0-9a-f]{64}", row["video_id"]),
            row["public_video_path"] is None,
            OFFICIAL_ARCHIVE.fullmatch(locator["archive_url"]),
            locator["compression_method"] in {0, 8},
            0 < locator["uncompressed_bytes"] <= MAX_MEMBER_BYTES,
            0 < locator["compressed_bytes"] <= MAX_MEMBER_BYTES,
            re.fullmatch(r"[0-9a-f]{8}", locator["crc32"]),
            locator["member_path"].lower().endswith(".mp4"),
        )):
            raise ValueError("Invalid or already public archive-backed clip")
    return sorted(expected, key=lambda row: (SPLIT_PRIORITY[row["split"]], row["video_id"]))


def verify_video(path, locator):
    if not path.is_file() or path.is_symlink() or path.stat().st_size != locator["uncompressed_bytes"]:
        return None
    digest = hashlib.sha256()
    crc = 0
    size = 0
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
            crc = zlib.crc32(block, crc)
            size += len(block)
    if size != locator["uncompressed_bytes"] or f"{crc:08x}" != locator["crc32"]:
        return None
    return digest.hexdigest()


def retry_after(error):
    value = error.headers.get("Retry-After") if error.headers else None
    if not value:
        return 0
    try:
        seconds = float(value)
    except ValueError:
        try:
            seconds = parsedate_to_datetime(value).timestamp() - time.time()
        except (TypeError, ValueError, OverflowError):
            return 0
    return max(0, seconds)


def extract_member(locator, *, alternate=False):
    transport = locator
    if alternate:
        url = locator["archive_url"]
        if not OFFICIAL_ARCHIVE.fullmatch(url):
            raise ValueError("Expected an official archive before retrying through the file route")
        archive_name = url.rsplit("/", 2)[-2]
        transport = {**locator, "archive_url": f"https://zenodo.org/records/4010759/files/{archive_name}?download=1"}
    # For ASCII member names, the header and the exact name bytes can share a
    # range. extract() still validates every header field and the decoded name.
    name = locator["member_path"]
    if not name.isascii():
        return extract(locator, reader=lambda _source, offset, size: paced_read(transport, offset, size))
    header_start = locator["local_header_offset"]
    prefix = paced_read(transport, header_start, LOCAL_HEADER.size + len(name))

    def reader(_source, offset, size):
        relative = offset - header_start
        if 0 <= relative and relative + size <= len(prefix):
            return prefix[relative:relative + size]
        return paced_read(transport, offset, size)

    return extract(locator, reader=reader)


def extract_with_retry(locator):
    range_errors = 0
    for attempt in range(6):
        server_delay = 0
        try:
            return extract_member(locator, alternate=range_errors >= 2)
        except RepackError as error:
            if str(error) not in RANGE_TRANSPORT_ERRORS:
                raise
            print(f"Zenodo range transport check failed: {error}.", flush=True)
            range_errors += 1
            if attempt == 5:
                raise
        except HTTPError as error:
            server_delay = retry_after(error)
            error.close()
            if error.code not in TRANSIENT_HTTP or attempt == 5:
                raise
            if error.code == 429:
                print("Zenodo rate limited one range request. Retrying after backoff.", flush=True)
                range_start_gate.pause(min(180, max(server_delay, 2 ** (attempt + 1))))
        except (URLError, TimeoutError, ConnectionError, IncompleteRead, RemoteDisconnected):
            if attempt == 5:
                raise
        time.sleep(min(180, max(server_delay, 2 ** (attempt + 1)) + random.random()))


def recover(row, output):
    identifier = row["video_id"]
    locator = row["official_archive"]
    final_path = output / f"{identifier}.mp4"
    if final_path.is_symlink() or (final_path.exists() and not final_path.is_file()):
        raise ValueError("Recovered output path is not a regular file")
    digest = verify_video(final_path, locator)
    if digest is not None:
        return identifier, digest, "reused"
    data = extract_with_retry(locator)
    expected_digest = hashlib.sha256(data).hexdigest()
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=output, prefix=f".{identifier}-", suffix=".part", delete=False) as stream:
            temporary = Path(stream.name)
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        if verify_video(temporary, locator) != expected_digest:
            raise ValueError("Staged video failed post-write SHA-256, CRC or size verification")
        os.replace(temporary, final_path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return identifier, expected_digest, "recovered"


def snapshot(receipt, rows, completed, failures):
    report = {
        "source_index_sha256": INDEX_SHA256,
        "expected": len(rows),
        "verified": len(completed),
        "failed": len(failures),
        "complete": len(completed) == len(rows) and not failures,
        "verified_bytes": sum(row["bytes"] for row in completed.values()),
        "verified_by_split": dict(Counter(row["split"] for row in completed.values())),
        "status_counts": dict(Counter(row["status"] for row in completed.values())),
        "failures_by_type": dict(Counter(failures.values())),
        "files": [completed[k] for k in sorted(completed)],
        "failures": {key: failures[key] for key in sorted(failures)},
    }
    with tempfile.NamedTemporaryFile(dir=receipt.parent, mode="w", encoding="utf-8", prefix=".receipt-", delete=False) as f:
        temporary = Path(f.name)
        json.dump(report, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(temporary, receipt)
    public_fields = ("expected", "verified", "failed", "complete", "verified_bytes", "verified_by_split", "status_counts", "failures_by_type")
    print(json.dumps({key: report[key] for key in public_fields}), flush=True)


def drive(rows, output, receipt, workers, stop):
    completed = {}
    failures = {}
    try:
        previous = json.loads(receipt.read_text())
        if previous.get("source_index_sha256") == INDEX_SHA256:
            rows = sorted(rows, key=lambda row: row["video_id"] not in previous.get("failures", {}))
    except (OSError, json.JSONDecodeError):
        pass
    snapshot(receipt, rows, completed, failures)
    queued = iter(rows)
    position = 0
    with ThreadPoolExecutor(max_workers=workers) as executor:
        pending = {}

        def fill_workers():
            while not stop.is_set() and len(pending) < workers:
                row = next(queued, None)
                if row is None:
                    break
                pending[executor.submit(recover, row, output)] = row

        fill_workers()
        while pending:
            finished, _ = wait(pending, return_when=FIRST_COMPLETED)
            for future in finished:
                row = pending.pop(future)
                try:
                    identifier, digest, state = future.result()
                    completed[identifier] = {
                        "video_id": identifier,
                        "sha256": digest,
                        "crc32": row["official_archive"]["crc32"],
                        "bytes": row["official_archive"]["uncompressed_bytes"],
                        "split": row["split"],
                        "status": state,
                    }
                except Exception as error:
                    if isinstance(error, HTTPError):
                        kind = f"HTTP {error.code}"
                    elif isinstance(error, RepackError) and str(error) in RANGE_TRANSPORT_ERRORS | INTEGRITY_ERRORS:
                        kind = str(error)
                    else:
                        kind = type(error).__name__
                    failures[row["video_id"]] = kind
                position += 1
                if position % 20 == 0:
                    snapshot(receipt, rows, completed, failures)
            fill_workers()
    snapshot(receipt, rows, completed, failures)
    if stop.is_set() and position < len(rows):
        return 130
    return int(bool(failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--index", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--workers", type=int, choices=range(1, 13), default=4)
    args = parser.parse_args()
    rows = targets(args.index)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=True)
    if args.output.is_symlink():
        raise ValueError("Recovery output must be a regular directory")
    output = args.output.resolve(strict=True)
    required = sum(row["official_archive"]["uncompressed_bytes"] for row in rows
                   if not (output / f"{row['video_id']}.mp4").exists())
    if shutil.disk_usage(output).free < required + 512 * 1024 * 1024:
        raise OSError("Insufficient free disk space for recovery and temporary writes")
    stop = Event()
    for signum in (signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, lambda *_: stop.set())
    with (output / ".recovery.lock").open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return drive(rows, output, output / "recovery-receipt.json", args.workers, stop)


if __name__ == "__main__":
    raise SystemExit(main())
