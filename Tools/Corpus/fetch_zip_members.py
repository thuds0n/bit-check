#!/usr/bin/env python3
"""Extract selected members of a remote ZIP archive using HTTP range requests.

Large research datasets are often published as one archive, while the corpus
needs only a few files from it. This reads the archive's central directory
and the requested members without storing the full archive. Every member's
CRC-32 is verified by the ZIP reader as it is extracted.

Usage:
    python3 -I Tools/Corpus/fetch_zip_members.py URL --list
    python3 -I Tools/Corpus/fetch_zip_members.py URL --output DIR \
        --pattern '*/mixture.wav' [--flatten-parent]

The server must support byte ranges. Existing output files are skipped.
Some hosts throttle each connection, so members are fetched concurrently
(--jobs), each worker using its own connection and archive reader.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import fnmatch
import http.client
import io
import shutil
import sys
import urllib.request
import zipfile
from pathlib import Path

USER_AGENT = "corpus-fetch/1.0"
BLOCK = 8 << 20  # 8 MiB read-ahead per range request.


def open_archive(url: str) -> tuple["HTTPRangeFile", zipfile.ZipFile]:
    remote = HTTPRangeFile(url)
    return remote, zipfile.ZipFile(io.BufferedReader(remote, buffer_size=BLOCK))


class HTTPRangeFile(io.RawIOBase):
    """A seekable, read-only file backed by HTTP range requests."""

    def __init__(self, url: str) -> None:
        self.url = url
        self.position = 0
        self.cache_start = 0
        self.cache = b""
        # A one-byte range request reveals the total length and confirms that
        # ranges are honoured (some servers reject HEAD intermittently).
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Range": "bytes=0-0"})
        with urllib.request.urlopen(request, timeout=120) as response:
            if response.status != 206:
                raise OSError(f"Server does not support range requests (HTTP {response.status})")
            self.length = int(response.headers["Content-Range"].rsplit("/", 1)[1])
            self.url = response.geturl()

    def readable(self) -> bool:
        return True

    def seekable(self) -> bool:
        return True

    def tell(self) -> int:
        return self.position

    def seek(self, offset: int, whence: int = io.SEEK_SET) -> int:
        base = {io.SEEK_SET: 0, io.SEEK_CUR: self.position, io.SEEK_END: self.length}[whence]
        self.position = max(0, base + offset)
        return self.position

    def _fetch(self, start: int, end: int) -> bytes:
        request = urllib.request.Request(self.url, headers={"User-Agent": USER_AGENT, "Range": f"bytes={start}-{end - 1}"})
        for attempt in range(5):
            try:
                with urllib.request.urlopen(request, timeout=120) as response:
                    if response.status != 206:
                        raise OSError(f"Server ignored the range request (HTTP {response.status})")
                    data = response.read()
                if len(data) == end - start:
                    return data
            except (OSError, http.client.HTTPException) as error:
                if attempt == 4:
                    raise
                print(f"  retrying range {start}-{end}: {error}", file=sys.stderr)
        raise OSError(f"Short read for range {start}-{end}")

    def read(self, size: int = -1) -> bytes:
        if size is None or size < 0:
            size = self.length - self.position
        size = min(size, self.length - self.position)
        if size <= 0:
            return b""
        cache_end = self.cache_start + len(self.cache)
        if not (self.cache_start <= self.position and self.position + size <= cache_end):
            end = min(self.length, self.position + max(size, BLOCK))
            self.cache = self._fetch(self.position, end)
            self.cache_start = self.position
        offset = self.position - self.cache_start
        data = self.cache[offset: offset + size]
        self.position += len(data)
        return data

    def readinto(self, buffer) -> int:
        data = self.read(len(buffer))
        buffer[: len(data)] = data
        return len(data)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("url")
    parser.add_argument("--list", action="store_true", help="List archive members and sizes")
    parser.add_argument("--pattern", action="append", default=[], help="fnmatch pattern; repeatable")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--jobs", type=int, default=8, help="Concurrent member downloads")
    parser.add_argument("--flatten-parent", action="store_true",
                        help="Name each output '<parent dir>.<ext>' (e.g. 'Song/mixture.wav' -> 'Song.wav')")
    arguments = parser.parse_args()

    remote, archive = open_archive(arguments.url)
    members = [info for info in archive.infolist() if not info.is_dir()]

    if arguments.list:
        for info in members:
            print(f"{info.file_size:>14} {info.filename}")
        print(f"{len(members)} members, archive {remote.length} bytes")
        return

    if not arguments.output or not arguments.pattern:
        sys.exit("--output and at least one --pattern are required to extract")
    selected = [info for info in members if any(fnmatch.fnmatch(info.filename, pattern) for pattern in arguments.pattern)]
    total = sum(info.file_size for info in selected)
    print(f"{len(selected)} members selected, {total / 1e9:.2f} GB")
    arguments.output.mkdir(parents=True, exist_ok=True)
    names = [Path(info.filename) for info in selected]
    names = [f"{member.parent.name}{member.suffix}" if arguments.flatten_parent else member.name for member in names]
    if len(set(names)) != len(names):
        sys.exit("Output names collide; choose a different naming option")

    def extract(info: zipfile.ZipInfo, name: str) -> str:
        destination = arguments.output / name
        if destination.exists() and destination.stat().st_size == info.file_size:
            return f"exists {name}"
        _, worker_archive = open_archive(arguments.url)
        temporary = destination.with_name(destination.name + ".partial")
        with worker_archive.open(info.filename) as source, temporary.open("wb") as target:
            shutil.copyfileobj(source, target, BLOCK)  # CRC-32 is checked at EOF.
        temporary.replace(destination)
        return f"{name} ({info.file_size / 1e6:.1f} MB)"

    failures = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=arguments.jobs) as pool:
        futures = {pool.submit(extract, info, name): name for info, name in zip(selected, names)}
        for index, future in enumerate(concurrent.futures.as_completed(futures), start=1):
            try:
                print(f"[{index}/{len(selected)}] {future.result()}", flush=True)
            except Exception as error:  # Report and continue; a rerun resumes.
                failures += 1
                print(f"[{index}/{len(selected)}] FAILED {futures[future]}: {error}", file=sys.stderr, flush=True)
    if failures:
        sys.exit(f"{failures} member(s) failed; rerun to retry them")


if __name__ == "__main__":
    main()
