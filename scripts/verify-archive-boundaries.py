#!/usr/bin/env python3
"""Independent round trips at stream, block and ZIP64 boundaries."""
import argparse
import binascii
import gzip
import hashlib
import json
import lzma
import os
from pathlib import Path
import platform
import random
import shutil
import struct
import subprocess
import tempfile
import unicodedata
import zipfile
import zlib


def run(*args, timeout=300, threads=None):
    env = None if threads is None else dict(os.environ, BINZIP_THREADS=str(threads))
    proc = subprocess.run([str(arg) for arg in args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=timeout, env=env,
                          creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if proc.returncode != 0:
        raise RuntimeError(f"{args}: {proc.returncode} {proc.stdout[-1400:].decode(errors='replace')}")


def verify(condition, detail):
    if not condition:
        raise ValueError(detail)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def stream_hash(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        h.update(chunk)
    return h.hexdigest()


def large_source(work, stored):
    # Include nonzero data on both sides of 4 GiB. Seeking creates a hole on
    # filesystems supporting sparse files, but we still allow for a full copy.
    boundary = 1 << 32
    needed = 20 if stored else 12
    verify(shutil.disk_usage(work).free >= needed << 30, f"Large ZIP64 tests need {needed} GiB free")
    source = work / "large.bin"
    with source.open("wb") as f:
        f.write(b"Binzip ZIP64 start\n")
        f.seek(boundary - 257)
        f.write(random.Random(983).randbytes(514))
    size = boundary + 257
    verify(source.stat().st_size == size, "Invalid large file fixture")
    return source, size, stream_hash_file(source)


def large_zip(work, cli, args, report, fixture):
    # Exercise the 32-bit size rollover independently of ZIP64's entry count.
    source, size, checksum = fixture
    out = work / "large.zip"
    run(cli, "a", "-q", "-fmt:zip", "-l:6", out, source, timeout=900)
    with zipfile.ZipFile(out) as z:
        verify(z.namelist() == [source.name], "Wrong large ZIP64 member list")
        entry = z.getinfo(source.name)
        verify(entry.file_size == size and entry.extract_version >= 45, "Wrong ZIP64 size or version")
        with z.open(entry) as f:
            verify(stream_hash(f) == checksum, "Large ZIP64 payload mismatch")
    run(cli, "t", "-q", out, timeout=900)
    if args.sevenzip:
        run(args.sevenzip, "t", out, timeout=900)
    if args.bandizip:
        run(args.bandizip, "t", out, timeout=900)
        destination = work / "large-bandizip"
        run(args.bandizip, "x", "-y", f"-o:{destination}", out, timeout=900)
        verify(stream_hash_file(destination / source.name) == checksum, "Bandizip large ZIP64 mismatch")
    report["zip64"] = dict(file_bytes=size, file_sha256=checksum, archive_bytes=out.stat().st_size,
                           archive_sha256=stream_hash_file(out))
    if args.keep_large:
        with args.keep_large.open("xb") as dest, out.open("rb") as src:
            shutil.copyfileobj(src, dest, length=1024 * 1024)


def large_stored_zip(work, cli, args, report, fixture):
    # Force a second local header and the central directory beyond 4 GiB.
    source, size, checksum = fixture
    tail = work / "tail.txt"
    tail.write_bytes(b"Binzip ZIP64 trailing file\n")
    out = work / "large-stored.zip"
    run(cli, "a", "-q", "-fmt:zip", "-l:0", out, source, tail, timeout=900)
    with zipfile.ZipFile(out) as z:
        verify(z.namelist() == [source.name, tail.name], "Wrong stored ZIP64 member order")
        first, last = z.infolist()
        verify(first.compress_type == zipfile.ZIP_STORED and first.file_size == first.compress_size == size,
               "Expected a large stored ZIP64 file")
        verify(z.start_dir > last.header_offset > 0xffffffff, "Expected 64-bit ZIP64 offsets")
        verify(z.read(last) == tail.read_bytes(), "Trailing ZIP64 file mismatch")
        with z.open(first) as f:
            verify(stream_hash(f) == checksum, "Stored ZIP64 data mismatch")
    if args.sevenzip:
        run(args.sevenzip, "t", out, timeout=900)
    readers = {"binzip": cli}
    if args.bandizip:
        readers["bandizip"] = args.bandizip
    for name, reader in readers.items():
        dest = work / f"stored-{name}"
        run(reader, "t", out, timeout=900)
        run(reader, "x", "-y", f"-o:{dest}", out, timeout=900)
        verify(stream_hash_file(dest / source.name) == checksum, f"{name} stored ZIP64 data mismatch")
        verify((dest / tail.name).read_bytes() == tail.read_bytes(), f"{name} trailing ZIP64 file mismatch")
    report["zip64_stored"] = dict(file_bytes=size, file_sha256=checksum, archive_bytes=out.stat().st_size,
                                  archive_sha256=stream_hash_file(out), tail_offset=last.header_offset,
                                  directory_offset=z.start_dir, extracted_by=list(readers))


def stream_hash_file(path):
    with path.open("rb") as f:
        return stream_hash(f)


def mixed_tree(work, cli, args):
    """Exercise the same input across sequential, batched and streaming ZIP writers."""
    unit = 512 << 10
    sizes = [0, 4095, 4096, 32767, 65535, unit - 1, unit, unit + 1, unit + 2,
             2 * unit, 3 * unit + 13, 16 * unit - 1, 16 * unit, 16 * unit + 1]
    rng = random.Random(781)
    tree = work / "mixed"
    (tree / "empty").mkdir(parents=True)
    expected = {}
    # One block over the threshold, and one exactly at the upper bound, must
    # fall back to Store. Their neighbours carry history across block edges.
    noise = {7, 12}
    for index, size in enumerate(sizes):
        member = tree / f"자료-{index // 4}" / f"part-{index:02d}.bin"
        member.parent.mkdir(exist_ok=True)
        if index in noise:
            data = rng.randbytes(size)
        else:
            pattern = rng.randbytes(8191)
            data = (pattern * (1 + size // len(pattern)))[:size]
        member.write_bytes(data)
        expected[member.relative_to(work).as_posix()] = (digest(data), index)
    dirs = {unicodedata.normalize("NFC", p.relative_to(work).as_posix()) + "/"
            for p in [tree, *tree.rglob("*")] if p.is_dir()}
    for p in [tree, *tree.rglob("*")]:
        os.utime(p, (1609459200, 1609459200))
    results = {}
    for level in (0, 1, 6, 9):
        hashes = []
        for threads in (1, 6):
            out = work / f"mixed-{level}-{threads}.zip"
            run(cli, "a", "-q", "-fmt:zip", f"-l:{level}", out, tree, threads=threads)
            hashes.append(stream_hash_file(out))
        verify(hashes[0] == hashes[1], f"Parallel ZIP bytes differ at level {level}")
        with zipfile.ZipFile(out) as z:
            names = [unicodedata.normalize("NFC", entry.filename) for entry in z.infolist()]
            verify(len(names) == len(set(names)) and set(names) == dirs.union(expected),
                   f"Unexpected mixed ZIP file list at level {level}")
            for name, entry in zip(names, z.infolist()):
                if entry.is_dir():
                    continue
                checksum, index = expected[name]
                with z.open(entry) as f:
                    verify(stream_hash(f) == checksum, f"Mixed ZIP data mismatch for {name}")
                if level == 0 or index in noise:
                    verify(entry.compress_type == zipfile.ZIP_STORED, f"Expected Store for {name}")
                elif sizes[index] > unit:
                    verify(entry.compress_type == zipfile.ZIP_DEFLATED, f"Expected Deflate for {name}")
        run(cli, "t", "-q", out)
        for tool in (args.sevenzip, args.bandizip):
            if tool:
                run(tool, "t", out)
        results[str(level)] = hashes[0]
    return dict(files=len(expected), sizes=sizes, threads=[1, 6], zip_sha256_by_level=results)


def external_gzip(raw, mode, strategy, level):
    # Multiple switching points per member, with synchronized, full-flush and
    # ordinary blocks, improve coverage of look-ahead and byte alignment.
    compressor = zlib.compressobj(level, zlib.DEFLATED, -15, 8, strategy)
    split = len(raw) // 3
    packed = compressor.compress(raw[:split]) + compressor.flush(mode)
    packed += compressor.compress(raw[split:]) + compressor.flush()
    return (b"\x1f\x8b\x08\x00" + b"\x00" * 4 + b"\x00\xff" + packed +
            struct.pack("<II", binascii.crc32(raw), len(raw)))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--sevenzip", type=Path, default=os.environ.get("BINZIP_7Z") or shutil.which("7zz") or shutil.which("7z"))
    parser.add_argument("--bandizip", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--large", action="store_true", help="Also verify a 4 GiB + 257 byte member (12 GiB free)")
    parser.add_argument("--large-stored", action="store_true",
                        help="Also verify ZIP64 member and directory offsets above 4 GiB (20 GiB free)")
    parser.add_argument("--keep-large", type=Path, help="Save the large ZIP for testing on another OS")
    args = parser.parse_args()
    if args.keep_large and (not args.large or args.keep_large.exists()):
        parser.error("--keep-large requires --large and a new destination")
    cli = args.binary.resolve(strict=True)
    args.output.parent.mkdir(exist_ok=True, parents=True)
    report = dict(platform=platform.platform(), engine={p.name: stream_hash_file(p)
                  for p in [cli, cli.with_suffix(".dll"), cli.with_name("Binzip.Engine.dll")] if p.is_file()},
                  sevenzip=bool(args.sevenzip), bandizip=bool(args.bandizip), complete=False, passed=[])

    def record(case=None):
        if case:
            report["passed"].append(case)
            print("PASS", case, flush=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    record()
    rng = random.Random(722)
    with tempfile.TemporaryDirectory(prefix="binzip-boundaries-") as tmp:
        work = Path(tmp)
        stream = work / "members.bin.gz"
        decoded = hashlib.sha256()
        sizes = [0, 1, 2, 3, 7, 8, 9, 257, 258, 259, 4095, 4096, 4097,
                 32767, 32768, 32769, 65534, 65535, 65536, 65537, 131071, 131072,
                 262143, 262144, 262145, 524287, 524288, 524289, 1048577]
        strategies = [zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED, zlib.Z_RLE, zlib.Z_FIXED, zlib.Z_HUFFMAN_ONLY]
        count = 0
        with stream.open("wb") as dest:
            for index, n in enumerate(sizes):
                for j, strategy in enumerate(strategies):
                    if (index + j) % 3 == 0:
                        raw = rng.randbytes(n)
                    else:
                        pattern = rng.randbytes([1, 2, 3, 13, 4095, 32767][(index + j) % 6])
                        raw = (pattern * (1 + n // len(pattern)))[:n]
                    mode = zlib.Z_SYNC_FLUSH if index % 2 else zlib.Z_FULL_FLUSH
                    dest.write(external_gzip(raw, mode, strategy, (index + j) % 10))
                    decoded.update(raw)
                    count += 1
        verify(digest(gzip.decompress(stream.read_bytes())) == decoded.hexdigest(), "invalid gzip test input")
        dest = work / "members"
        run(cli, "x", "-q", "-y", f"-o:{dest}", stream)
        files = list(dest.rglob("*"))
        verify(len(files) == 1 and digest(files[0].read_bytes()) == decoded.hexdigest(), "gzip member data")
        record(f"{count} concatenated external gzip members with different zlib strategies and flush modes")

        many = work / "many.zip"
        # Exceed the 16-bit count with directory entries. A delete causes the
        # engine to re-emit a ZIP64 directory without creating 65k disk files.
        with zipfile.ZipFile(many, "w") as z:
            for i in range(65536):
                z.writestr(f"d{i:05d}/", b"")
            z.writestr("remove", b"drop")
            z.writestr("sentinel.txt", b"Binzip ZIP64 test\n")
        run(cli, "d", "-q", many, "remove")
        with zipfile.ZipFile(many) as z:
            verify(len(z.infolist()) == 65537 and z.namelist()[-1] == "sentinel.txt", "ZIP64 entry count")
            verify(all(item.filename == f"d{i:05d}/" and item.is_dir() for i, item in enumerate(z.infolist()[:-1])),
                   "ZIP64 directory order")
            verify(z.read("sentinel.txt") == b"Binzip ZIP64 test\n", "ZIP64 payload")
        run(cli, "t", "-q", many)
        if args.sevenzip:
            run(args.sevenzip, "t", many)
        if args.bandizip:
            run(args.bandizip, "t", many)
        record("65,537 ZIP64 entries after rewrite")
        report["mixed_zip"] = mixed_tree(work, cli, args)
        record("Byte-identical mixed ZIP trees with 1 and 6 threads, levels 0, 1, 6 and 9")

        # Incompressible blocks, repeats at an odd distance and a very short
        # final fragment. Check an ordinary archive independently at each level.
        noise = rng.randbytes((1 << 20) + 29)
        data = noise + b"Q" * 1048400 + noise[5:] + b"hola" * 57000
        data += rng.randbytes((1 << 22) + 1 - len(data))
        source = work / "blocks.bin"
        source.write_bytes(data)
        for fmt in ["zip", "xz", "7z"]:
            for level in [1, 3, 6, 9]:
                out = work / f"level-{level}.{fmt}"
                run(cli, "a", "-q", f"-fmt:{fmt}", f"-l:{level}", out, source)
                run(cli, "t", "-q", out)
                if fmt == "zip":
                    with zipfile.ZipFile(out) as z:
                        verify(z.read(source.name) == data, f"ZIP data at level {level}")
                if fmt == "xz":
                    verify(lzma.decompress(out.read_bytes()) == data, f"XZ data at level {level}")
                if fmt == "7z":
                    if not args.sevenzip:
                        parser.error("7-Zip is needed for independent validation")
                    dest = work / f"sevenzip-{level}"
                    run(args.sevenzip, "x", "-y", f"-o{dest}", out)
                    verify((dest / source.name).read_bytes() == data, f"7z data at level {level}")
                if args.bandizip:
                    run(args.bandizip, "t", out)
                    dest = work / f"bz-{level}-{fmt}"
                    run(args.bandizip, "x", "-y", f"-o:{dest}", out)
                    files = [p for p in dest.rglob("*") if p.is_file()]
                    verify(len(files) == 1 and files[0].read_bytes() == data, f"Bandizip {fmt} data at level {level}")
                record(f"{fmt} level {level} with one byte beyond 4 MiB")
        if args.large or args.large_stored:
            fixture = large_source(work, args.large_stored)
        if args.large:
            large_zip(work, cli, args, report, fixture)
            record("ZIP64 with a 4 GiB + 257 byte file")
        if args.large_stored:
            large_stored_zip(work, cli, args, report, fixture)
            record("Stored ZIP64 with a trailing member and central directory beyond 4 GiB")
    report["complete"] = True
    record()


if __name__ == "__main__":
    main()
