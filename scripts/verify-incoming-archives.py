#!/usr/bin/env python3
"""Check incoming Bandizip archives and plain RAR, ALZ and EGG fixtures.

Run prepare with a Windows Bandizip CLI, then verify the generated directory
with each Binzip CLI. The bundle includes hashes of the repository fixtures,
not copies of them. Verification needs the same fixture files.
"""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import platform
import runpy
import struct
import subprocess
import tempfile
import unicodedata
import zlib

FIXTURES = Path(__file__).resolve().parents[1] / "Tests/BinzipEngineTests/Fixtures"
SAMPLES = {
    "rar": [
        "rar4_audio", "rar4_best", "rar4_delta", "rar4_e8e9", "rar4_normal",
        "rar4_ppmd", "rar4_rgb", "rar4_solid", "rar4_split", "rar4_store", "rar4_x86",
        "rar5_best", "rar5_blake2", "rar5_delta", "rar5_e8e9", "rar5_fastest", "rar5_normal",
        "rar5_solid", "rar5_solid_split.part1", "rar5_split.part1", "rar5_store", "rar5_x86",
    ],
    "alz": ["bzip2", "bzip2_dlz", "deflate_empty", "deflate_pure", "dir_tree", "low", "normal", "split_store"],
    "egg": ["directories", "extattr", "globalcomment", "lorem_short_readonlyhidden",
            "lzma_simple", "posix_small", "small_kor"],
}
EXTENSIONS = {"zip": "zip", "7z": "7z", "tar": "tar", "tgz": "tar.gz", "gz": "gz", "xz": "xz"}


def check(condition, message):
    if not condition:
        raise ValueError(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def file_hash(path):
    return digest(path.read_bytes())


def snapshot(folder):
    result = {}
    for p in sorted(folder.rglob("*")):
        name = unicodedata.normalize("NFC", p.relative_to(folder).as_posix())
        check(not p.is_symlink() and name not in result, f"Unexpected file {name}")
        result[name] = "dir" if p.is_dir() else file_hash(p)
    return result


def run(*args, cwd=None, required=True):
    proc = subprocess.run(list(map(str, args)), cwd=cwd, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=120,
                          creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    if required and proc.returncode:
        raise RuntimeError(f"{args}: {proc.stdout[-500:]!r}")
    return proc.returncode


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def fixtures():
    for fmt, stems in SAMPLES.items():
        for stem in stems:
            source = FIXTURES / fmt / f"{stem}.{fmt}"
            parts = [source]
            if "split.part1" in stem:
                parts = sorted(source.parent.glob(stem.replace(".part1", ".part*") + ".rar"))
            elif "split" in stem:
                parts = sorted(source.parent.glob(stem + ".*"))
            yield source, {p.name: file_hash(p) for p in parts}


def egg_reference(path):
    # For these specific tiny, single-block fixtures the name and data are
    # available directly. Decode the Deflate member with Python's zlib.
    data = path.read_bytes()
    start = data.index(bytes.fromhex("ac91850a")) + 4
    flags, length = struct.unpack_from("<BH", data, start)
    name_start = start + 3
    if flags == 8:
        # The locale precedes the filename and is excluded from its length.
        check(data[name_start:name_start + 2] == (949).to_bytes(2, "little"), "Expected EGG CP949")
        name_start += 2
        encoding = "cp949"
    else:
        check(flags == 0, "Unexpected EGG name flag")
        encoding = "ascii"
    name = data[name_start:name_start + length].decode(encoding)
    check(name == {"small_kor.egg": "작은.txt", "posix_small.egg": "posix.txt"}[path.name],
          "Unexpected EGG reference filename")
    block = data.index(bytes.fromhex("130cb502")) + 4
    method, _, size, count, crc = struct.unpack_from("<BBIII", data, block)
    check(method in (0, 1), "Unexpected test fixture method")
    packed = data[block + 18:block + 18 + count]
    body = zlib.decompress(packed, -15) if method else packed
    check(len(body) == size and zlib.crc32(body) == crc, "EGG reference failed")
    return {name: digest(body)}


def alz_reference(path, actual):
    # In these two fixtures the same two CP949 names accompany short raw
    # Deflate streams. Inspect their original bytes if a reference tool
    # decoded different filenames. Check all other entries independently.
    out = dict(actual)
    data = path.read_bytes()
    for name in ("한글파일.txt", "뷁테스트.txt"):
        raw_name = name.encode("cp949")
        pos = data.index(raw_name)
        check(data[pos - 23:pos - 19] == b"BLZ\x01", "Unexpected ALZ local header")
        check(int.from_bytes(data[pos - 19:pos - 17], "little") == len(raw_name), "Wrong ALZ name length")
        crc, count, size = struct.unpack_from("<IHH", data, pos - 8)
        start = pos + len(raw_name)
        body = zlib.decompress(data[start:start + count], -15)
        check(len(body) == size and zlib.crc32(body) == crc, "ALZ reference failed")
        matches = [key for key, value in out.items() if value == digest(body)]
        check(len(matches) == 1, "Missing or ambiguous ALZ reference file")
        out[name] = out.pop(matches[0])
    return out


def fixture_case(bz, source, volumes):
    with tempfile.TemporaryDirectory(prefix="binzip-fixture-") as tmp:
        result = run(bz, "t", source, required=False)
        extracted = run(bz, "x", "-y", "-o:" + tmp, source, required=False)
        observed = snapshot(Path(tmp))
    case = dict(kind="fixture", path=source.relative_to(FIXTURES).as_posix(),
                volumes=volumes, bz_test=result, bz_extract=extracted)
    if source.name in ("posix_small.egg", "small_kor.egg"):
        expected = egg_reference(source)
        case["reference"] = "EGG single member name, length, CRC and Store or raw Deflate"
        if result == extracted == 0:
            check(expected == observed, f"Unexpected EGG data in {source.name}")
    else:
        check(result == extracted == 0 and observed, f"Bandizip failed on {source.name}")
        expected = observed
        case["reference"] = "Bandizip"
        if source.name in ("low.alz", "normal.alz"):
            expected = alz_reference(source, observed)
            case["reference"] = "Bandizip + CP949 local header, raw Deflate and CRC"
            check(sorted(expected.values()) == sorted(observed.values()), "ALZ content mismatch")
    case.update(expected=expected, bz_matches=observed == expected and result == extracted == 0,
                bz_different_paths=sorted(observed.keys() ^ expected.keys()) if extracted == 0 else [])
    return case

def variants():
    for fmt, ext in EXTENSIONS.items():
        source = "payload.bin" if fmt in ("gz", "xz") else "tree"
        levels = [(None, False)] if fmt == "tar" else [(1, False), (6, False), (9, False)]
        if fmt in ("zip", "7z"):
            levels += [(0, False), (6, True)]
        for level, split in levels:
            name = fmt + (f"-l{level}" if level is not None else "") + ("-split" if split else "")
            yield fmt, name, source, ext, level, split


def prepare(base, bz):
    base.mkdir(parents=True)
    report = dict(bandizip_sha256=file_hash(bz), cases=[])
    # Share the exact deterministic tree used for the other direction.
    with tempfile.TemporaryDirectory(prefix="binzip-source-") as tmp:
        runpy.run_path(str(Path(__file__).with_name("verify-bandizip-formats.py")))["prepare"](Path(tmp))
        sources = Path(tmp) / "inputs"
        tree = {"tree": "dir", **{"tree/" + k: v for k, v in snapshot(sources / "tree").items()}}
        for fmt, name, source, ext, level, split in variants():
            expected = tree if source == "tree" else {source: file_hash(sources / source)}
            folder = base / "archives" / name
            folder.mkdir(parents=True)
            archive = folder / (source + "." + ext)
            args = [f"-l:{level}"] if level is not None else []
            if split:
                args.append("-v:512k")
            run(bz, "c", "-y", f"-fmt:{fmt}", *args, archive, source, cwd=sources)
            if not archive.exists():
                archive = archive.with_name(archive.name + ".001")
            volumes = snapshot(folder)
            check(len(volumes) > 1 if split else len(volumes) == 1, "Wrong number of volumes")
            run(bz, "t", archive)
            report["cases"].append(dict(kind="bandizip", path=archive.relative_to(base).as_posix(),
                                        volumes=volumes, expected=expected, bz_test=0))
    for source, volumes in fixtures():
        report["cases"].append(fixture_case(bz, source, volumes))
    check(file_hash(bz) == report["bandizip_sha256"], "Bandizip changed")
    save(base / "incoming.json", report)
    print(f"Prepared {len(report['cases'])} incoming archives", flush=True)


def verify(base, cli, output):
    inputs = json.loads((base / "incoming.json").read_text(encoding="utf-8"))
    tools = [cli, cli.with_suffix(".dll"), cli.with_name("Binzip.Engine.dll")]
    report = dict(reader={p.name: file_hash(p) for p in tools if p.is_file()}, os=platform.platform(),
                  manifest_sha256=file_hash(base / "incoming.json"), cases=[], complete=False)
    existing = {p.relative_to(FIXTURES).as_posix(): volumes for p, volumes in fixtures()}
    variants_left = {name for _, name, *_ in variants()}
    counts = collections.Counter()
    output.parent.mkdir(exist_ok=True, parents=True)
    for case in inputs["cases"]:
        rel = case["path"]
        if case["kind"] == "fixture":
            check(existing.pop(rel) == case["volumes"], f"Fixture differs for {rel}")
            archive = FIXTURES / rel
        else:
            check(case["kind"] == "bandizip", f"Unknown case for {rel}")
            archive = (base / rel).resolve(strict=True)
            check(archive.is_relative_to(base / "archives"), "Unexpected incoming path")
            variants_left.remove(archive.parent.name)
            check(snapshot(archive.parent) == case["volumes"], f"Volume mismatch for {rel}")
        with tempfile.TemporaryDirectory(prefix="binzip-import-") as tmp:
            run(cli, "t", "-q", archive)
            run(cli, "x", "-q", "-y", "-o:" + tmp, archive)
            actual = snapshot(Path(tmp))
            expected = case["expected"]
            differences = sorted(k for k in actual.keys() | expected.keys() if actual.get(k) != expected.get(k))
            check(not differences, f"Incoming mismatch for {rel}: {differences}")
            row = dict(path=rel, passed=True, files=sum(v != "dir" for v in actual.values()))
            report["cases"].append(row)
            counts[case["kind"]] += 1
            save(output, report)
    check(not existing and not variants_left, "Missing incoming cases")
    check(report["reader"] == {p.name: file_hash(p) for p in tools if p.is_file()}, "Reader changed")
    report.update(complete=True, counts=dict(counts), matched_files=sum(c["files"] for c in report["cases"]))
    save(output, report)
    print(counts, report["matched_files"], "files verified", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=("prepare", "verify"))
    parser.add_argument("base", type=Path)
    parser.add_argument("--bz", type=Path)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.stage == "prepare":
        if not args.bz or args.base.exists():
            parser.error("prepare needs --bz and a new base directory")
        prepare(args.base.resolve(), args.bz.resolve(strict=True))
    else:
        if not args.binary or not args.output:
            parser.error("verify needs --binary and --output")
        verify(args.base.resolve(strict=True), args.binary.resolve(strict=True), args.output)


if __name__ == "__main__":
    main()
