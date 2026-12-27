#!/usr/bin/env python3
"""Reproducible release-CLI benchmark; uses only Python's standard library.

Example: python3 scripts/benchmark-engine.py --binary .build/release/binzip \
    --output .build/benchmark.json
Pass --baseline an earlier JSON report to print before/after speedups.
Or use --compare-binary to alternate two binaries on the same inputs.
Inputs live in a temporary directory. Every creation is checked outside timing.
"""
import argparse
import bz2
import hashlib
import json
import lzma
import platform
import random
import shutil
import statistics
import subprocess
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path


def binaries(path):
    # Include the managed assemblies behind a .NET apphost.
    return {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
            for p in (path, path.with_suffix(".dll"), path.with_name("Binzip.Engine.dll")) if p.is_file()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--compare-binary", type=Path)
    parser.add_argument("--size-mib", type=int, default=4)
    parser.add_argument("--repeats", type=int, default=3)
    args = parser.parse_args()
    if args.size_mib < 1 or args.repeats < 1:
        parser.error("size and repeats must be positive")
    binary = args.binary.resolve()
    fingerprint = binaries(binary)
    comparison = binaries(args.compare_binary.resolve()) if args.compare_binary else None
    results = {}
    comparison_results = {}
    if args.baseline and args.compare_binary:
        parser.error("use either --baseline or --compare-binary")
    baseline = json.loads(args.baseline.read_text()) if args.baseline else None
    if baseline and baseline["size_mib"] != args.size_mib:
        parser.error("baseline size must match --size-mib")

    def run(command, executable=binary):
        process = subprocess.run([str(executable), *map(str, command)],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.PIPE,
                                 creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        if process.returncode:
            raise RuntimeError(f"{executable.name} {command}: " + process.stderr.decode(errors="replace"))

    def measure(name, command, size, before=lambda: None, validate=lambda: None, output_path=None):
        times = {"current": [], "comparison": []}
        sizes = {}
        candidates = [("current", binary)]
        if args.compare_binary:
            candidates.append(("comparison", args.compare_binary.resolve()))
        for iteration in range(args.repeats + 1):
            for kind, executable in candidates[::1 if iteration % 2 == 0 else -1]:
                before()
                start = time.perf_counter()
                run(command, executable)
                elapsed = time.perf_counter() - start
                if output_path:
                    sizes[kind] = output_path.stat().st_size
                validate()
                if iteration:  # one untimed warmup for each binary
                    times[kind].append(elapsed)
        median = statistics.median(times["current"])
        results[name] = {"seconds": median, "samples": times["current"],
                         "mib_per_second": size / (1024 * 1024) / median}
        if sizes:
            results[name]["archive_bytes"] = sizes["current"]
        comparison = ""
        if args.compare_binary:
            old = statistics.median(times["comparison"])
            comparison_results[name] = {"seconds": old, "samples": times["comparison"],
                                        "mib_per_second": size / (1024 * 1024) / old}
            if sizes:
                comparison_results[name]["archive_bytes"] = sizes["comparison"]
            comparison = f"  {old / median:.2f}x"
        elif baseline and name in baseline["results"]:
            comparison = f'  {baseline["results"][name]["seconds"] / median:.2f}x'
        print(f"{name:24} {median:8.4f}s {results[name]['mib_per_second']:9.1f} MiB/s{comparison}", flush=True)

    with tempfile.TemporaryDirectory(prefix="binzip-bench-") as directory:
        root = Path(directory)
        size = args.size_mib * 1024 * 1024
        records = b"".join(
            f'{i:06d},binzip,folder/{i % 97},archive engine benchmark item {i % 31}\n'.encode()
            for i in range(20000)
        )
        text = (records * (size // len(records) + 1))[:size]
        noise = random.Random(20261018).randbytes(size)
        inputs = {"text": text, "random": noise}
        input_hashes = {name: hashlib.sha256(data).hexdigest() for name, data in inputs.items()}
        for name, payload in inputs.items():
            (root / f"{name}.bin").write_bytes(payload)
        # Larger stored data makes checksum cost visible above process startup.
        stored = noise * 4
        store_path = root / "stored.zip"
        with zipfile.ZipFile(store_path, "w", compression=zipfile.ZIP_STORED) as archive:
            archive.writestr("stored.bin", stored)
        measure("zip-store-test", ["t", "-q", store_path], len(stored))
        extract_dir = root / "extracted"
        def clear_stored():
            if extract_dir.exists():
                shutil.rmtree(extract_dir)

        def validate_stored():
            assert (extract_dir / "stored.bin").read_bytes() == stored
        measure("zip-store-extract", ["x", "-q", "-y", f"-o:{extract_dir}", store_path],
                len(stored), before=clear_stored, validate=validate_stored)
        small_path = root / "small-files.zip"
        with zipfile.ZipFile(small_path, "w", compression=zipfile.ZIP_STORED) as archive:
            for index in range(1000):
                archive.writestr(f"entry-{index:04}.bin", noise[:128])
        measure("zip-1000-small-files", ["t", "-q", small_path], 1000 * 128)
        for name, payload in inputs.items():
            path = root / f"external-{name}.zip"
            with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as archive:
                archive.writestr(f"{name}.bin", payload)
            measure(f"inflate-{name}", ["t", "-q", path], size)
        for suffix, encode in (("bz2", bz2.compress), ("xz", lzma.compress)):
            path = root / f"external.{suffix}"
            path.write_bytes(encode(text))
            measure(f"decode-{suffix}", ["t", "-q", path], size)
        random_xz = root / "random.xz"
        random_xz.write_bytes(lzma.compress(noise))
        measure("decode-xz-random", ["t", "-q", random_xz], size)

        # A sparse on-disk TAR isolates listing cost without allocating 512 MiB.
        tar_path = root / "large.tar"
        tar_size = 512 * 1024 * 1024
        with tar_path.open("wb") as output:
            header = tarfile.TarInfo("large.bin")
            header.size = tar_size
            output.write(header.tobuf())
            output.seek(tar_size, 1)
            output.write(bytes(1024))
        measure("tar-list-512mib", ["l", "-q", tar_path], tar_size)

        for fmt, name, extra in (
            ("zip", "text", []), ("zip", "random", []),
            ("xz", "text", []), ("xz", "random", []),
            ("7z", "text", []), ("tar", "random", []),
            ("zip", "random", ["-l:0", "-p:benchmark"]),
        ):
            output = root / f"output.{fmt}"
            source = root / f"{name}.bin"
            encrypted = bool(extra)
            label = "zip-aes-store" if encrypted else f"encode-{fmt}-{name}"

            def validate():
                if fmt == "zip" and not encrypted:
                    with zipfile.ZipFile(output) as archive:
                        assert archive.read(source.name) == inputs[name]
                elif fmt == "xz":
                    assert lzma.decompress(output.read_bytes()) == inputs[name]
                elif fmt == "tar":
                    with tarfile.open(output) as archive:
                        assert archive.extractfile(source.name).read() == inputs[name]
                else:
                    # Also compare extracted bytes, not just the internal CRC.
                    dest = root / "verify"
                    if dest.exists():
                        shutil.rmtree(dest)
                    run(["x", "-q", "-y", "-p:benchmark", f"-o:{dest}", output])
                    assert (dest / source.name).read_bytes() == inputs[name]

            measure(label, ["a", "-q", f"-fmt:{fmt}", "-l:6", *extra, output, source],
                    size, before=lambda: output.unlink(missing_ok=True), validate=validate, output_path=output)
            if encrypted:
                measure("zip-aes-test", ["t", "-q", "-p:benchmark", output], size)

    if fingerprint != binaries(binary) or (args.compare_binary and comparison != binaries(args.compare_binary.resolve())):
        raise RuntimeError("A benchmark binary changed during the run")
    report = {"binary": str(binary), "binary_sha256": fingerprint[binary.name], "binary_files_sha256": fingerprint,
              "platform": platform.platform(), "size_mib": args.size_mib,
              "python": platform.python_version(), "input_sha256": input_hashes,
              "repeats": args.repeats, "results": results}
    if args.compare_binary:
        report["comparison_binary"] = str(args.compare_binary.resolve())
        report["comparison_sha256"] = comparison[args.compare_binary.resolve().name]
        report["comparison_files_sha256"] = comparison
        report["comparison_results"] = comparison_results
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
