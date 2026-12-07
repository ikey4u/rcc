#!/usr/bin/env python3
"""Pure-Python RPM v3 payload extractor supporting SVR4 newc/crc cpio archives."""

from __future__ import annotations

import bz2
from collections import defaultdict
import gzip
import io
import lzma
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys

RPM_LEAD_MAGIC = b"\xed\xab\xee\xdb"
RPM_LEAD_SIZE = 96
RPM_HEADER_MAGIC = b"\x8e\xad\xe8\x01"
RPM_HEADER_INTRO_SIZE = 16
RPM_INDEX_ENTRY_SIZE = 16

CPIO_HEADER_SIZE = 110
CPIO_MAGICS = (b"070701", b"070702")
CPIO_TRAILER = "TRAILER!!!"


def align_up(value: int, alignment: int) -> int:
    return ((value + alignment - 1) // alignment) * alignment


def pad_to_4(length: int) -> int:
    return (4 - (length % 4)) % 4


def parse_rpm_payload_offset(fp: io.BufferedReader) -> int:
    lead = fp.read(RPM_LEAD_SIZE)
    if len(lead) != RPM_LEAD_SIZE or lead[:4] != RPM_LEAD_MAGIC:
        raise ValueError("Input file is not a valid RPM archive (bad lead magic)")

    sig_intro = fp.read(RPM_HEADER_INTRO_SIZE)
    if len(sig_intro) != RPM_HEADER_INTRO_SIZE or sig_intro[:4] != RPM_HEADER_MAGIC:
        raise ValueError("Invalid RPM signature header magic")
    _, _, sig_nindex, sig_hsize = struct.unpack(">4s4sII", sig_intro)
    sig_total = RPM_HEADER_INTRO_SIZE + sig_nindex * RPM_INDEX_ENTRY_SIZE + sig_hsize
    sig_padded = align_up(sig_total, 8)

    main_offset = RPM_LEAD_SIZE + sig_padded
    fp.seek(main_offset)
    main_intro = fp.read(RPM_HEADER_INTRO_SIZE)
    if len(main_intro) != RPM_HEADER_INTRO_SIZE or main_intro[:4] != RPM_HEADER_MAGIC:
        raise ValueError("Invalid RPM main header magic")
    _, _, main_nindex, main_hsize = struct.unpack(">4s4sII", main_intro)
    return main_offset + RPM_HEADER_INTRO_SIZE + main_nindex * RPM_INDEX_ENTRY_SIZE + main_hsize


def read_exact(stream: io.BufferedIOBase, size: int) -> bytes:
    chunks: list[bytes] = []
    remaining = size
    while remaining > 0:
        chunk = stream.read(remaining)
        if not chunk:
            raise EOFError(f"Unexpected EOF while reading cpio stream ({remaining} bytes short)")
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


def sanitize_relative_path(raw_name: str, destination: Path) -> Path | None:
    stripped = raw_name.lstrip("/")
    while stripped.startswith("./"):
        stripped = stripped[2:]
    if not stripped or stripped == ".":
        return None
    parts = [part for part in stripped.split("/") if part and part != "."]
    if not parts:
        return None
    if any(part == ".." for part in parts):
        raise ValueError(f"Unsafe path traversal entry in RPM archive: {raw_name!r}")
    target = destination.joinpath(*parts)
    # Lexical parent check (symlinks inside destination must not trigger resolve traversal rejections,
    # while '..' components are already forbidden above).
    try:
        target.relative_to(destination)
    except ValueError as exc:
        raise ValueError(f"Path escapes destination: {raw_name!r}") from exc
    return target


def remove_existing(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.is_dir():
        shutil.rmtree(path)


def extract_cpio_stream(stream: io.BufferedIOBase, destination: Path) -> None:
    pending_hardlinks: dict[tuple[int, int, int], list[tuple[Path, int]]] = defaultdict(list)

    while True:
        header = read_exact(stream, CPIO_HEADER_SIZE)
        magic = header[:6]
        if magic not in CPIO_MAGICS:
            raise ValueError(f"Unsupported or corrupt cpio magic: {magic!r}")

        fields = [int(header[6 + i * 8 : 6 + (i + 1) * 8], 16) for i in range(13)]
        (
            ino,
            mode,
            _uid,
            _gid,
            nlink,
            _mtime,
            filesize,
            devmajor,
            devminor,
            _rdevmajor,
            _rdevminor,
            namesize,
            _check,
        ) = fields

        raw_name_bytes = read_exact(stream, namesize)
        name_pad = pad_to_4(CPIO_HEADER_SIZE + namesize)
        if name_pad:
            read_exact(stream, name_pad)

        name = raw_name_bytes.rstrip(b"\x00").decode("utf-8", errors="surrogateescape")
        data = read_exact(stream, filesize) if filesize > 0 else b""
        data_pad = pad_to_4(filesize)
        if data_pad:
            read_exact(stream, data_pad)

        if name == CPIO_TRAILER:
            break

        dest_path = sanitize_relative_path(name, destination)
        if dest_path is None:
            continue

        file_type = stat.S_IFMT(mode)
        perm = mode & 0o777

        if file_type == stat.S_IFDIR:
            dest_path.mkdir(parents=True, exist_ok=True)
            os.chmod(dest_path, perm | 0o700)
        elif file_type == stat.S_IFLNK:
            dest_path.parent.mkdir(parents=True, exist_ok=True)
            remove_existing(dest_path)
            os.symlink(os.fsdecode(data), dest_path)
        elif file_type == stat.S_IFREG:
            dest_path.parent.mkdir(parents=True, exist_ok=True)
            key = (devmajor, devminor, ino)
            if nlink > 1 and filesize == 0:
                pending_hardlinks[key].append((dest_path, perm))
                continue

            remove_existing(dest_path)
            with open(dest_path, "wb") as out:
                out.write(data)
            os.chmod(dest_path, perm | 0o200)

            if key in pending_hardlinks:
                for link_path, link_perm in pending_hardlinks.pop(key):
                    link_path.parent.mkdir(parents=True, exist_ok=True)
                    remove_existing(link_path)
                    try:
                        os.link(dest_path, link_path)
                    except OSError:
                        shutil.copy2(dest_path, link_path)
                    os.chmod(link_path, link_perm | 0o200)
        else:
            # Ignore block/char devices, FIFOs, sockets in sysroot RPMs.
            continue

    # Materialize any empty-file hardlink groups whose final link also had filesize == 0.
    for _key, links in pending_hardlinks.items():
        first_path: Path | None = None
        for link_path, _link_perm in links:
            link_path.parent.mkdir(parents=True, exist_ok=True)
            remove_existing(link_path)
            if first_path is None:
                with open(link_path, "wb"):
                    pass
                os.chmod(link_path, 0o644)
                first_path = link_path
            else:
                try:
                    os.link(first_path, link_path)
                except OSError:
                    shutil.copy2(first_path, link_path)
                os.chmod(link_path, 0o644)


def open_decompressed_payload(fp: io.BufferedReader, payload_offset: int, destination: Path) -> None:
    fp.seek(payload_offset)
    magic = fp.read(6)
    fp.seek(payload_offset)

    if magic == b"\xfd7zXZ\x00":
        with lzma.LZMAFile(fp, mode="rb") as stream:
            extract_cpio_stream(io.BufferedReader(stream), destination)
    elif magic.startswith(b"\x1f\x8b"):
        with gzip.GzipFile(fileobj=fp, mode="rb") as stream:
            extract_cpio_stream(io.BufferedReader(stream), destination)
    elif magic.startswith(b"BZh"):
        with bz2.BZ2File(fp, mode="rb") as stream:
            extract_cpio_stream(io.BufferedReader(stream), destination)
    elif magic.startswith(b"\x28\xb5\x2f\xfd"):
        proc = subprocess.Popen(
            ["zstd", "-dc"],
            stdin=fp,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert proc.stdout is not None
        assert proc.stderr is not None
        try:
            extract_cpio_stream(io.BufferedReader(proc.stdout), destination)
        finally:
            proc.stdout.close()
            stderr_output = proc.stderr.read().decode("utf-8", errors="replace")
            proc.stderr.close()
            rc = proc.wait()
        if rc != 0:
            raise RuntimeError(f"zstd decompression failed (exit {rc}): {stderr_output.strip()}")
    else:
        raise ValueError(f"Unsupported RPM payload compression magic: {magic!r}")


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.stderr.write(f"usage: {argv[0]} <archive.rpm> <destination-dir>\n")
        return 64

    archive_path = Path(argv[1])
    dest_dir = Path(argv[2])
    if not archive_path.is_file():
        sys.stderr.write(f"RPM archive is not a regular file: {archive_path}\n")
        return 66

    dest_dir.mkdir(parents=True, exist_ok=True)
    with open(archive_path, "rb") as raw_fp:
        buf_fp = io.BufferedReader(raw_fp)
        payload_offset = parse_rpm_payload_offset(buf_fp)
        open_decompressed_payload(buf_fp, payload_offset, dest_dir)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
