#!/usr/bin/env python3
"""Verify archive exchange with macOS. Only --require-macos counts as a native run."""
import argparse
import hashlib
import io
import json
import os
import platform
import random
import shutil
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import unicodedata
import zipfile
from pathlib import Path

MIB = 1024 * 1024
MTIME = 1700000000
SCRIPT = "launch.command"
MAC = sys.platform == "darwin"


def check(ok, what):
    if not ok:
        raise ValueError(what)


def run(*cmd):
    result = subprocess.run([str(x) for x in cmd], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240,
                            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if result.returncode:
        raise RuntimeError(f"{cmd} returned {result.returncode}\n{result.stdout[-1800:].decode('utf-8', 'replace')}")


def nfc(path):
    return unicodedata.normalize("NFC", str(path))


def digest_stream(stream):
    h = hashlib.sha256()
    for chunk in iter(lambda: stream.read(MIB), b""):
        h.update(chunk)
    return h.hexdigest()


def digest(path):
    with path.open("rb") as src:
        return digest_stream(src)


def snapshot(root):
    result = {}
    for item in sorted(root.rglob("*")):
        name = nfc(item.relative_to(root).as_posix())
        check(name not in result and not item.is_symlink(), f"Unexpected path {name!r}")
        result[name] = "dir" if item.is_dir() else digest(item)
    return result


def compare(actual, expected):
    diff = [k for k in expected.keys() | actual.keys() if expected.get(k) != actual.get(k)]
    check(not diff, f"Missing, unexpected or mismatching entries: {sorted(diff)!r}")


def corpus(parent):
    tree = parent / "tree"
    leaf = tree / unicodedata.normalize("NFD", "한글 폴더/Café 日本語 😀.txt")
    leaf.parent.mkdir(parents=True)
    leaf.write_text("Binzip\n한국어\n", encoding="utf-8")
    (tree / "empty dir").mkdir()
    (tree / "empty").touch()
    # A byte length over 100 also exercises the long-name handling of TAR.
    (tree / ("한" * 38 + ".txt")).write_bytes(b"long")
    (tree / SCRIPT).write_bytes(b"#!/bin/sh\nexit 0\n" + b"# reusable payload\n" * 4096)
    (tree / SCRIPT).chmod(0o755)
    rng = random.Random(408)
    noise = rng.getrandbits((3 * MIB + 17) * 8).to_bytes(3 * MIB + 17, "little")
    mixed = tree / "blocks.bin"
    # Data on both sides of 512 KiB and 2/4 MiB boundaries. Exercise stored,
    # repeated, shifted and compressible LZMA2 chunks within the same stream.
    with mixed.open("wb") as f:
        f.write(b"macOS\n" * 24579)
        f.write(noise)
        f.write(b"\0" * (MIB + 1))
        f.write(noise[311:])
        f.write(b"lines of ordinary text with repeats\n" * 89534)
        f.write(noise[:32799])
    for path in tree.rglob("*"):
        if path.is_file():
            os.utime(path, (MTIME, MTIME))
    return tree


def check_zip(path, expected):
    actual = {}
    with zipfile.ZipFile(path) as z:
        for item in z.infolist():
            name = item.filename.rstrip("/")
            check(name == nfc(name) and name not in actual, f"Non-NFC or duplicate path: {name!r}")
            check(name.isascii() or item.flag_bits & 0x800, f"Missing UTF-8 flag: {name}")
            check(name.isascii() or item.create_system != 0, f"FAT host breaks macOS UnZip UTF-8 names: {name}")
            if item.is_dir():
                actual[name] = "dir"
                continue
            with z.open(item) as src:
                actual[name] = digest_stream(src)
            fields = io.BytesIO(item.extra)
            found = False
            while header := fields.read(4):
                key, size = struct.unpack("<HH", header)
                data = fields.read(size)
                if key == 0x5455:
                    found = (data[0] & 1) and struct.unpack_from("<I", data, 1)[0] == MTIME
            check(found, f"UT timestamp mismatch: {name}")
            if MAC and name == "tree/" + SCRIPT:
                check(item.create_system == 3 and item.external_attr >> 16 & 0o111, "ZIP execute bit lost")
    compare(actual, expected)


def check_tar(path, expected):
    actual = {}
    with tarfile.open(path) as tar:
        for item in tar:
            name = item.name.rstrip("/")
            check(name == nfc(name) and name not in actual, f"Unexpected TAR name {name!r}")
            if item.isdir():
                actual[name] = "dir"
            else:
                with tar.extractfile(item) as src:
                    actual[name] = digest_stream(src)
                if MAC and name == "tree/" + SCRIPT:
                    check(item.mode & 0o111, "TAR execute bit lost")
    compare(actual, expected)


def foreign_zip(path):
    # Write raw decomposed UTF-8 even on a filesystem that normalizes names.
    name = unicodedata.normalize("NFD", "서류/Café 한글.txt")
    content = "외부 ZIP\n".encode("utf-8")
    with zipfile.ZipFile(path, "w") as z:
        z.comment = b"archive comment"
        z.writestr(name, content)
        for key, mode, data in [(SCRIPT, 0o100755, b"# executable\n" * 10240),
                                ("tiny", 0o100640, b"stored"), ("empty dir/", 0o040750, b"")]:
            info = zipfile.ZipInfo(key)
            info.create_system = 3
            info.external_attr = (mode << 16) | (16 if key.endswith("/") else 0)
            info.comment = ("comment " + key).encode("utf-8")
            z.writestr(info, data, compress_type=zipfile.ZIP_DEFLATED if key == SCRIPT else zipfile.ZIP_STORED)
        z.writestr("remove", b"delete me")
    return {"서류": "dir", nfc(name): hashlib.sha256(content).hexdigest(), "empty dir": "dir",
            "tiny": hashlib.sha256(b"stored").hexdigest(),
            SCRIPT: hashlib.sha256(b"# executable\n" * 10240).hexdigest()}


def check_edit(path):
    with zipfile.ZipFile(path) as z:
        check("remove" not in z.namelist() and z.testzip() is None, "Invalid ZIP after deletion")
        check(z.comment == b"archive comment", "Archive comment lost")
        for key, mode in [(SCRIPT, 0o100755), ("tiny", 0o100640), ("empty dir/", 0o040750)]:
            info = z.getinfo(key)
            check(info.create_system == 3 and info.external_attr >> 16 == mode, f"Unix mode lost: {key}")
            check(info.comment == ("comment " + key).encode(), f"Entry comment lost: {key}")


def check_legacy_name(cli, root, cp, name):
    # Keep both headers unflagged and the same length. Python's writer normally
    # re-encodes every non-ASCII name as UTF-8. The Shift-JIS sample also has a
    # 0x5c trail byte which must not be mistaken for a directory separator.
    raw = name.encode(f"cp{cp}")
    placeholder = b"_" * len(raw)
    data = f"ZIP legacy filename {cp}\n".encode("ascii")
    path = root / f"legacy-{cp}.zip"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(placeholder.decode("ascii"), data)
    packed = path.read_bytes()
    check(packed.count(placeholder) == 2, "Missing legacy name in ZIP fixture")
    path.write_bytes(packed.replace(placeholder, raw))
    dest = root / f"extracted-{cp}"
    run(cli, "x", "-q", "-y", f"-cp:{cp}", f"-o:{dest}", path)
    compare(snapshot(dest), {name: hashlib.sha256(data).hexdigest()})


def check_unflagged_utf8(cli, root):
    # macOS ditto writes decomposed UTF-8 names without the language flag.
    # Reproduce it on every CI platform and check the manual override too.
    path = root / "unflagged.zip"
    name = "한글/Café 日本語 😀.txt"
    disk_name = unicodedata.normalize("NFD", name)
    data = b"decomposed UTF-8"
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(disk_name, data)
        central = z.start_dir
    packed = bytearray(path.read_bytes())
    for offset in (6, central + 8):
        flags, = struct.unpack_from("<H", packed, offset)
        check(flags & 0x800, "Missing original language flag")
        struct.pack_into("<H", packed, offset, flags & ~0x800)
    path.write_bytes(packed)
    for cp, expected in [("auto", name), ("437", disk_name.encode("utf-8").decode("cp437"))]:
        dest = root / ("unflagged-" + cp)
        run(cli, "x", "-q", "-y", f"-cp:{cp}", f"-o:{dest}", path)
        compare(snapshot(dest), {nfc(expected.split("/")[0]): "dir",
                                 nfc(expected): hashlib.sha256(data).hexdigest()})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--sevenzip", type=Path, default=os.getenv("BINZIP_7Z") or shutil.which("7zz") or shutil.which("7z"))
    parser.add_argument("--bandizip", type=Path)
    parser.add_argument("--require-macos", action="store_true")
    args = parser.parse_args()
    if args.require_macos and not MAC:
        parser.error("--require-macos needs Darwin with ditto, tar and unzip")
    if args.require_macos and not args.sevenzip:
        parser.error("Install sevenzip or specify --sevenzip for independent 7z validation")
    cli = args.binary.resolve(strict=True)
    report = dict(platform=platform.platform(), machine=platform.machine(), native_macos=MAC,
                  producer={p.name: digest(p) for p in (cli, cli.with_suffix(".dll"), cli.with_name("Binzip.Engine.dll")) if p.is_file()},
                  sevenzip=bool(args.sevenzip), bandizip=bool(args.bandizip), passed=[], complete=False)
    args.output.parent.mkdir(parents=True, exist_ok=True)

    def record(name):
        if name:
            report["passed"].append(name)
            print("PASS", name, flush=True)
        args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

    record(None)
    with tempfile.TemporaryDirectory(prefix="binzip-interop-") as tmp:
        base = Path(tmp)
        tree = corpus(base / "source")
        expected = snapshot(tree.parent)
        report["inputs"] = expected

        def verify_dir(dest, mode=False):
            compare(snapshot(dest), expected)
            if MAC and mode:
                check((dest / "tree" / SCRIPT).stat().st_mode & stat.S_IXUSR, "Extracted execute bit lost")

        for fmt, ext in [("zip", "zip"), ("7z", "7z"), ("tgz", "tar.gz"), ("txz", "tar.xz")]:
            archive = base / ("tree." + ext)
            run(cli, "a", "-q", "-fmt:" + fmt, archive, tree)
            dest = base / ("own-" + fmt)
            run(cli, "x", "-q", "-y", f"-o:{dest}", archive)
            verify_dir(dest, fmt != "7z")
            record(fmt + " round trip")
            if fmt == "zip":
                check_zip(archive, expected)
                record("ZIP Python, UTF-8, NFC, CRC and timestamps")
            if fmt in ("tgz", "txz"):
                check_tar(archive, expected)
                record(fmt + " Python tarfile")
            if fmt in ("zip", "7z") and args.sevenzip:
                dest = base / ("seven-" + fmt)
                run(args.sevenzip, "x", "-y", f"-o{dest}", archive)
                verify_dir(dest)
                record(fmt + " 7-Zip")
            if args.bandizip:
                dest = base / ("bandizip-" + fmt)
                run(args.bandizip, "t", archive)
                run(args.bandizip, "x", "-y", f"-o:{dest}", archive)
                if (dest / "tree.tar").is_file():
                    inner = dest / "tree.tar"
                    dest = base / ("inner-" + fmt)
                    run(args.bandizip, "t", inner)
                    run(args.bandizip, "x", "-y", f"-o:{dest}", inner)
                verify_dir(dest)
                record(fmt + " Bandizip test and extraction")
            if MAC and fmt == "zip":
                run("/usr/bin/unzip", "-t", archive)
                # -t alone succeeds even when macOS UnZip would recode a path
                # to invalid filesystem bytes during extraction.
                dest = base / "unzip"
                run("/usr/bin/unzip", "-q", archive, "-d", dest)
                verify_dir(dest, mode=True)
                dest = base / "apple"
                run("/usr/bin/ditto", "-x", "-k", archive, dest)
                verify_dir(dest, mode=True)
                record("macOS unzip and ditto")
            if MAC and fmt in ("tgz", "txz"):
                dest = base / ("apple-" + fmt)
                dest.mkdir()
                run("/usr/bin/tar", "-xf", archive, "-C", dest)
                verify_dir(dest, mode=True)
                record(fmt + " macOS tar")
        if MAC:
            incoming = base / "ditto.zip"
            run("/usr/bin/ditto", "-c", "-k", "--norsrc", "--keepParent", tree, incoming)
            dest = base / "from-ditto"
            run(cli, "x", "-q", "-y", f"-o:{dest}", incoming)
            verify_dir(dest, mode=True)
            record("ZIP created by macOS ditto")
        incoming = base / "foreign.zip"
        remaining = foreign_zip(incoming)
        dest = base / "from-python"
        run(cli, "x", "-q", "-y", f"-o:{dest}", incoming)
        compare(snapshot(dest), {**remaining, "remove": hashlib.sha256(b"delete me").hexdigest()})
        record("External ZIP, decomposed Unicode")
        run(cli, "d", "-q", incoming, "remove")
        check_edit(incoming)
        dest = base / "edited"
        run(cli, "x", "-q", "-y", f"-o:{dest}", incoming)
        compare(snapshot(dest), remaining)
        if MAC:
            check((dest / SCRIPT).stat().st_mode & stat.S_IXUSR, "Execute bit lost after ZIP edit")
        record("ZIP edit preserves paths, Unix modes, comments and data")
        check_unflagged_utf8(cli, base)
        record("Unflagged UTF-8 ZIP, auto and explicit CP437")
        for cp, name in [(949, "압축 문서.txt"), (932, "表とソフト.txt"),
                         (936, "简体中文.txt"), (950, "繁體中文.txt"), (437, "Café.txt")]:
            check_legacy_name(cli, base, cp, name)
            record(f"ZIP explicit CP{cp} filename")
    report["complete"] = True
    record(None)


if __name__ == "__main__":
    main()
