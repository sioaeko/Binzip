#!/usr/bin/env python3
"""Alternate two release CLIs on the same files. Every output is independently decoded.

Example
  python3 scripts/benchmark-archive-workloads.py --before old/binzip --after new/binzip \
      --sevenzip /opt/homebrew/bin/7zz --output comparison.json --repeats 3
  python3 scripts/benchmark-archive-workloads.py --before old/binzip --after new/binzip \
      --case xz:random:128 --case zip:file --file archive.zip --output large.json
"""
import argparse
import gzip
import hashlib
import json
import lzma
import os
import platform
import random
import shutil
import statistics
import subprocess
import tempfile
import time
import unicodedata
import zipfile
from pathlib import Path

MIB = 1024 * 1024
DEFAULT = ["zip:records:32", "zip:random:32", "zip:source:32", "gz:records:32",
           "xz:records:32", "xz:random:128", "7z:records:32", "7z:random:128",
           "inflate:records:32", "inflate:random:32", "unxz:records:32",
           "unxz:random:32", "delete:folders:4096"]


def sha256(stream):
    h = hashlib.sha256()
    while True:
        chunk = stream.read(MIB)
        if not chunk:
            return h.hexdigest()
        h.update(chunk)


def digest(path):
    with path.open("rb") as stream:
        return sha256(stream)


def binaries(cli):
    # A framework-dependent .NET apphost can be identical across different builds.
    files = [cli, cli.with_suffix(".dll"), cli.with_name("Binzip.Engine.dll")]
    return {p.name: digest(p) for p in files if p.is_file()}


def run(cmd, **opts):
    p = subprocess.run([str(x) for x in cmd], stdin=subprocess.DEVNULL,
                       stderr=subprocess.PIPE, stdout=subprocess.DEVNULL,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0), **opts)
    if p.returncode:
        raise RuntimeError(f"{cmd[0]} {cmd[1]} exited {p.returncode} {p.stderr.decode(errors='replace')[-1024:]}")


def create_input(path, kind, size, args):
    if kind == "file":
        shutil.copyfile(args.file, path)
        return
    rand = random.Random(27)
    if kind == "random":
        with path.open("wb") as stream:
            for _ in range(size):
                stream.write(rand.randbytes(MIB))
        return
    if kind == "records":
        seed = b"".join(f"{i:06d},binzip,folder/{i%97},archive engine benchmark item {i%31}\n".encode()
                        for i in range(20000))
    elif kind == "logs":
        with path.open("wb") as stream:
            i = 0
            while stream.tell() < size * MIB:
                line = (f"{i:09d} timestamp={i+167896716} user:{i%5678} "
                        f"file={i%17217}.tar.gz 200 status=ok\n").encode()
                stream.write(line[:size * MIB - stream.tell()])
                i += 1
        return
    elif kind == "source":
        # pathlib sorts Windows paths case-insensitively. Keep the byte order of
        # a source corpus identical when moving between Windows and macOS.
        sources = sorted(args.source.rglob("*.swift"), key=lambda p: p.relative_to(args.source).as_posix())
        seed = b"\n".join(p.read_bytes() for p in sources)
    elif kind == "mixed":
        seed = rand.randbytes(487644) + b"binzip\tunicode-precomposed\n" * 21111 + rand.randbytes(246512)
    elif kind == "distance":
        seed = rand.randbytes(6 * MIB + 233)
    else:
        raise ValueError(kind)
    if not seed:
        raise ValueError(f"Empty input for {kind}")
    with path.open("wb") as f:
        while f.tell() < size * MIB:
            f.write(seed[:size * MIB - f.tell()])


def zip_entry(name, method=zipfile.ZIP_STORED):
    # Match timestamps, host ID and attributes across OSes and runs.
    item = zipfile.ZipInfo(name, (2020, 1, 1, 0, 0, 0))
    item.create_system = 3
    item.external_attr = (0o40755 << 16) | 16 if name.endswith("/") else 0o100644 << 16
    item.compress_type = method
    return item


def case_setup(spec, base, args):
    fmt, kind, *count = spec.split(":")
    size = int(count[0]) if count else 0
    if kind == "file" and not args.file:
        raise ValueError("Provide --file for a file workload")
    if size < 1 and kind != "file":
        raise ValueError("Provide an input size in MiB, file count or folder count")
    if fmt == "folder":
        if kind != "files":
            raise ValueError("Use folder:files:COUNT")
        tree = base / "tree"
        tree.mkdir()
        output = base / "files.zip"
        rand = random.Random(2026)
        expected = {"tree/": None}
        contents = 0
        for i in range(size):
            data = (rand.randbytes(32 * 1024) if i % 4 == 0 else
                    b"".join(f"{i:06d},{j:05d},contents of file {i % 31} line {j % 13}\n".encode()
                             for j in range(720)))
            item = tree / f"file-{i:04d}.txt"
            item.write_bytes(data)
            contents += len(data)
            expected["tree/" + item.name] = hashlib.sha256(data).hexdigest()

        def verify_folder():
            with zipfile.ZipFile(output) as z:
                if len(z.infolist()) != len(expected) or set(z.namelist()) != expected.keys():
                    raise ValueError("Wrong folder member list")
                for filename, checksum in expected.items():
                    if checksum is not None and hashlib.sha256(z.read(filename)).hexdigest() != checksum:
                        raise ValueError(f"Content mismatch: {filename}")

        signature = hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest()
        return (["a", "-q", "-fmt:zip", "-l:6", output, tree], lambda: output.unlink(missing_ok=True),
                verify_folder, output, dict(input_bytes=contents, files=size, manifest_sha256=signature,
                                            check="python.zipfile + member list and file SHA256"))
    if fmt in ("zip-tree", "7z-tree", "extract-tree", "test-tree", "extract-7z-tree", "test-7z-tree"):
        if kind != "file" or not args.file:
            raise ValueError("Use a tree workload with a known ZIP supplied by --file")
        # Use a real release tree. Materialize regular files only, including
        # their original subdirectories. Reject ambiguous or unsafe input paths.
        tree = base / "tree"
        tree.mkdir()
        expected = {}
        contents = 0
        with zipfile.ZipFile(args.file) as archive:
            for info in archive.infolist():
                parts = info.filename.rstrip("/").split("/")
                if (any(p in ("", ".", "..") or "\\" in p or ":" in p for p in parts)
                        or info.external_attr >> 28 == 10):
                    raise ValueError(f"Unsupported input path: {info.filename!r}")
                if info.is_dir():
                    continue
                path = tree.joinpath(*parts)
                path.parent.mkdir(exist_ok=True, parents=True)
                with path.open("xb") as dst, archive.open(info) as src:
                    shutil.copyfileobj(src, dst, MIB)
                key = unicodedata.normalize("NFC", "tree/" + info.filename)
                if key in expected:
                    raise ValueError("Duplicate normalized input member")
                expected[key] = digest(path)
                contents += path.stat().st_size
        if not expected:
            raise ValueError("The release ZIP does not contain regular files")
        data = dict(input_bytes=contents, files=len(expected), filename=args.file.name,
                    input_sha256=digest(args.file),
                    manifest_sha256=hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest())
        def verify_paths(folder, prefix):
            actual = {}
            for p in folder.rglob("*"):
                if not p.is_file():
                    continue
                key = unicodedata.normalize("NFC", prefix + p.relative_to(folder).as_posix())
                if p.is_symlink() or key in actual:
                    raise ValueError("Invalid or duplicate extracted member")
                actual[key] = digest(p)
            if actual != expected:
                raise ValueError("Extracted release files differ from input")

        if fmt in ("extract-7z-tree", "test-7z-tree"):
            if not args.sevenzip:
                raise ValueError("Pass --sevenzip for a reference input")
            reference = base / "external.7z"
            # Pin metadata and thread count to produce repeatable reference bytes.
            run([args.sevenzip, "a", "-t7z", "-mx=5", "-mmt=1", "-mtm=off", "-mta=off", "-mtc=off",
                 "-ms=on", reference, tree])
            data.update(original_archive_sha256=digest(reference), compressed_bytes=reference.stat().st_size,
                        sevenzip_sha256=digest(args.sevenzip))
            if fmt == "test-7z-tree":
                data["check"] = "7-Zip test + CLI integrity check"
                run([args.sevenzip, "t", reference])
                return (["t", "-q", reference], lambda: None, lambda: None, None, data)
            dest = base / "output"
            data["check"] = "7-Zip producer + CLI extraction, paths and SHA256"

            def cleanup_7z():
                if dest.exists():
                    shutil.rmtree(dest)

            return (["x", "-q", "-y", f"-o:{dest}", reference], cleanup_7z,
                    lambda: verify_paths(dest, ""), None, data)
        if fmt == "test-tree":
            data["check"] = "original ZIP + Python CRC and SHA256 manifest + CLI integrity check"
            return (["t", "-q", args.file.resolve()], lambda: None, lambda: None, None, data)
        if fmt == "extract-tree":
            dest = base / "output"

            def prepare_tree():
                if dest.exists():
                    shutil.rmtree(dest)

            def verify_tree():
                verify_paths(dest, "tree/")

            data["check"] = "original ZIP + extracted file manifest and SHA256"
            return (["x", "-q", "-y", f"-o:{dest}", args.file.resolve()], prepare_tree, verify_tree, None, data)
        if fmt == "7z-tree":
            if not args.sevenzip:
                raise ValueError("Pass --sevenzip for independent 7z validation")
            output = base / "release.7z"

            def verify_7z_tree():
                with tempfile.TemporaryDirectory(dir=base) as folder:
                    run([args.sevenzip, "x", "-y", "-o" + folder, output])
                    verify_paths(Path(folder), "")

            data["check"] = "7-Zip extraction + file manifest and SHA256"
            return (["a", "-q", "-fmt:7z", "-l:6", output, tree], lambda: output.unlink(missing_ok=True),
                    verify_7z_tree, output, data)
        output = base / "release.zip"

        def verify_release():
            actual = {}
            with zipfile.ZipFile(output) as archive:
                for item in archive.infolist():
                    if item.is_dir():
                        continue
                    key = unicodedata.normalize("NFC", item.filename)
                    if key in actual:
                        raise ValueError("Duplicate release member")
                    with archive.open(item) as src:
                        actual[key] = sha256(src)
            if actual != expected:
                raise ValueError("Compressed release files differ from input")

        data["check"] = "Python zipfile + file manifest and SHA256"
        return (["a", "-q", "-fmt:zip", "-l:6", output, tree], lambda: output.unlink(missing_ok=True),
                verify_release, output, data)
    if fmt == "edit":
        # One file remains untouched. Check its contents independently even if
        # the implementation reuses the original compressed stream.
        raw = base / "input.bin"
        create_input(raw, kind, size, args)
        source = base / "original.zip"
        output = base / "edited.zip"
        expected = digest(raw)
        with zipfile.ZipFile(source, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            with archive.open(zip_entry(raw.name, zipfile.ZIP_DEFLATED), "w") as dst, raw.open("rb") as src:
                shutil.copyfileobj(src, dst, MIB)
            archive.writestr(zip_entry("drop/a.txt", zipfile.ZIP_DEFLATED), b"remove this")
        def check_edit():
            with zipfile.ZipFile(output) as archive:
                if archive.namelist() != [raw.name]:
                    raise ValueError("Wrong edited archive members")
                with archive.open(raw.name) as f:
                    if sha256(f) != expected:
                        raise ValueError("Edited entry content mismatch")
        return (["d", "-q", output, "drop"], lambda: shutil.copyfile(source, output), check_edit,
                output, dict(input_bytes=raw.stat().st_size, input_sha256=expected,
                             original_archive_bytes=source.stat().st_size, original_archive_sha256=digest(source),
                             check="python.zipfile + SHA256"))
    if fmt == "delete":
        if kind != "folders":
            raise ValueError("Use delete:folders:COUNT")
        # Removing selected directories must preserve similar names and unrelated files.
        names = [f"d{i:04x}" for i in range(size)]
        if size > 5000 and os.name == "nt":
            raise ValueError("Choose at most 5000 folders to fit Windows' command-line limit")
        source = base / "original.zip"
        output = base / "edited.zip"
        keep = {f"{name}x/keep/": b"" for name in names}
        keep["한글/keep.txt"] = "파일\n".encode()
        with zipfile.ZipFile(source, "w") as archive:
            for name in names:
                for j in range(8):
                    archive.writestr(zip_entry(f"{name}/docs/{j}.txt"), b"data")
            for name, payload in keep.items():
                archive.writestr(zip_entry(name), payload)

        def prepare():
            shutil.copyfile(source, output)

        def validate():
            with zipfile.ZipFile(output) as z:
                if len(z.namelist()) != len(keep) or {n: z.read(n) for n in z.namelist()} != keep:
                    raise ValueError("Incorrect set of surviving entries")

        return (["d", "-q", output, *names], prepare, validate, output,
                dict(input_sha256=digest(source), input_bytes=source.stat().st_size,
                     entries=size * 8 + len(keep), removed_folders=size, check="python.zipfile + expected paths and bytes"))

    raw = base / "input.bin"
    create_input(raw, kind, size, args)
    expected = digest(raw)
    meta = dict(input_bytes=raw.stat().st_size, input_sha256=expected)
    if kind == "file":
        meta["filename"] = args.file.name
    if fmt in ("inflate", "unxz"):
        archive = base / ("input.zip" if fmt == "inflate" else "input.xz")
        if fmt == "inflate":
            with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as z:
                with z.open(zip_entry(raw.name, zipfile.ZIP_DEFLATED), "w") as dst, raw.open("rb") as src:
                    shutil.copyfileobj(src, dst, MIB)
        else:
            with lzma.open(archive, "wb", preset=6) as dst, raw.open("rb") as src:
                shutil.copyfileobj(src, dst, MIB)
        extracted = base / "out"
        meta.update(compressed_bytes=archive.stat().st_size, original_archive_sha256=digest(archive),
                    check="external input + extracted SHA256")

        def validate_extract():
            files = [p for p in extracted.rglob("*") if p.is_file()]
            if len(files) != 1 or digest(files[0]) != expected:
                raise ValueError("Incorrect extraction")

        def clean():
            if extracted.exists():
                shutil.rmtree(extracted)

        return ["x", "-q", "-y", f"-o:{extracted}", archive], clean, validate_extract, None, meta

    if fmt not in ("zip", "7z", "xz", "gz"):
        raise ValueError(fmt)
    out = base / ("result." + fmt)
    if fmt == "7z" and not args.sevenzip:
        raise ValueError("Pass --sevenzip for independent 7z validation")
    meta["check"] = {"7z": "7-Zip", "zip": "python.zipfile", "xz": "python.lzma", "gz": "python.gzip"}[fmt] + " + SHA256"

    def verify():
        if fmt == "7z":
            with tempfile.TemporaryDirectory(dir=base) as dest:
                run([args.sevenzip, "x", "-y", "-o" + dest, out])
                paths = [p for p in Path(dest).rglob("*") if p.is_file()]
                if len(paths) != 1 or paths[0].name != raw.name:
                    raise ValueError("Wrong 7z member list")
                actual = digest(paths[0])
        elif fmt == "zip":
            with zipfile.ZipFile(out) as archive:
                if archive.namelist() != [raw.name]:
                    raise ValueError("Wrong ZIP member list")
                with archive.open(raw.name) as stream:
                    actual = sha256(stream)
        else:
            with (lzma.open if fmt == "xz" else gzip.open)(out, "rb") as stream:
                actual = sha256(stream)
        if actual != expected:
            raise ValueError(f"Incorrect {fmt} round trip")

    return (["a", "-q", "-fmt:" + fmt, "-l:6", out, raw], lambda: out.unlink(missing_ok=True),
            verify, out, meta)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--before", type=Path, required=True)
    parser.add_argument("--after", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--case", dest="cases", action="append")
    parser.add_argument("--file", type=Path)
    parser.add_argument("--source", type=Path, default=Path(__file__).resolve().parents[1] / "Sources")
    parser.add_argument("--sevenzip", type=Path, default=os.getenv("BINZIP_7Z") or shutil.which("7zz") or shutil.which("7z"))
    parser.add_argument("--repeats", type=int, default=3)
    args = parser.parse_args()
    if args.repeats < 1:
        parser.error("repeats must be positive")
    engines = {"before": args.before.resolve(strict=True), "after": args.after.resolve(strict=True)}
    if args.sevenzip:
        args.sevenzip = args.sevenzip.resolve(strict=True)
    fingerprints = {k: binaries(p) for k, p in engines.items()}
    report = dict(platform=platform.platform(), machine=platform.machine(), cpu_count=os.cpu_count(),
                  python=platform.python_version(), threads=os.getenv("BINZIP_THREADS", "default"),
                  binaries_sha256=fingerprints, repetitions=args.repeats, level=6,
                  method="Alternate order. CLI wall time including startup and IO. First run per binary excluded. Verification outside timing.",
                  results={})
    args.output.parent.mkdir(parents=True, exist_ok=True)
    for spec in args.cases or DEFAULT:
        with tempfile.TemporaryDirectory(prefix="binzip-benchmark-") as temp:
            cmd, prepare, check, out, row = case_setup(spec, Path(temp), args)
            samples = {label: [] for label in engines}
            sizes = {label: [] for label in engines}
            for i in range(args.repeats + 1):
                for label in list(engines)[::1 if i % 2 == 0 else -1]:
                    prepare()
                    started = time.perf_counter()
                    run([engines[label], *cmd])
                    duration = time.perf_counter() - started
                    check()
                    if i:
                        samples[label].append(duration)
                        if out:
                            sizes[label].append(out.stat().st_size)
            for label in engines:
                median = statistics.median(samples[label])
                row[label] = dict(seconds=median, samples=samples[label])
                if not spec.startswith("delete:"):
                    row[label]["MiB_per_second"] = row["input_bytes"] / MIB / median
                if out:
                    row[label]["archive_bytes"] = statistics.median(sizes[label])
                    row[label]["sizes"] = sizes[label]
            speedup = row["speedup"] = row["before"]["seconds"] / row["after"]["seconds"]
            if fingerprints != {k: binaries(p) for k, p in engines.items()}:
                raise RuntimeError("The binaries changed while timing them")
            report["results"][spec] = row
            args.output.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
            print(f"{spec:<25} {row['before']['seconds']:.4f}s -> {row['after']['seconds']:.4f}s  {speedup:.2f}x", flush=True)


if __name__ == "__main__":
    main()
