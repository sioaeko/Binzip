#!/usr/bin/env python3
"""Validate ZIP extraction, CRC, overwrite ordering and bounded read-ahead.

Use --measure on macOS or on Windows with psutil to record process high-water
marks. Use benchmark-archive-workloads.py for separate timing measurements.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import unicodedata
import zipfile
import zlib

MIB = 1 << 20
STAMP = (2021, 3, 2, 1, 2, 4)
TIME = datetime.datetime(*STAMP).timestamp()


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def digest(file):
    h = hashlib.sha256()
    with file.open("rb") as f:
        for part in iter(lambda: f.read(MIB), b""):
            h.update(part)
    return h.hexdigest()


def binaries(cli):
    paths = (cli, cli.with_suffix(".dll"), cli.with_name("Binzip.Engine.dll"))
    return {p.name: digest(p) for p in paths if p.is_file()}


def make_zip(file):
    # Put the first two full members exactly at the 64 MiB queue limit.
    # Then alternate members on both sides of the size cutoffs and span
    # several 32-entry look-ahead windows. Include a large stored member.
    sizes = [32 * MIB, 32 * MIB, 32 * MIB - 1, 32 * MIB + 1, 32 * MIB, 32 * MIB,
             4095, 4096, 4097, 0, 1, MIB + 33, 2 * MIB]
    sizes += [16000 + 997 * (i % 43) for i in range(80)]
    expected = {}
    with zipfile.ZipFile(file, "w") as archive:
        for i, n in enumerate(sizes):
            name = f"자료-{i % 3}/item-{i:03d}.bin"
            header = zipfile.ZipInfo(name, STAMP)
            header.create_system = 3
            header.external_attr = 0o100644 << 16
            header.compress_type = zipfile.ZIP_STORED if i in (10, 12) else zipfile.ZIP_DEFLATED
            h = hashlib.sha256()
            seed = (f"member-{i:03d} ".encode() + bytes(range(239))) * 1024
            with archive.open(header, "w") as member:
                for off in range(0, n, len(seed)):
                    data = seed[:n - off]
                    member.write(data)
                    h.update(data)
            expected[name] = h.hexdigest()
    with zipfile.ZipFile(file) as archive:
        check(archive.testzip() is None, "Invalid ZIP fixture")
        check(archive.namelist() == list(expected), "Invalid member order")
    return expected, sum(sizes)


def corrupt_crc(source, corrupt):
    data = bytearray(source.read_bytes())
    with zipfile.ZipFile(source) as archive:
        pos = archive.start_dir
        for _ in range(2):
            pos += 46 + sum(struct.unpack_from("<3H", data, pos + 28))
        check(data[pos:pos + 4] == b"PK\x01\x02", "Missing central entry")
        data[pos + 16] ^= 1
        bad = archive.namelist()[2]
    corrupt.write_bytes(data)
    with zipfile.ZipFile(corrupt) as archive:
        check(archive.testzip() == bad, "Wrong fixture member CRC")
    return bad


def check_deflate_end(root, cli):
    # Both malformed entries have the correct CRC for the declared bytes.
    # The first stream lacks a final block, the second has an extra byte.
    archive = root / "deflate-end.zip"
    body = b"Binzip end of member\n" * 16000
    names = ["unfinished.bin", "extra.bin", "ok.bin"]
    with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
        for name in names:
            z.writestr(name, body + (b"x" if name == names[1] else b""))
    data = bytearray(archive.read_bytes())
    with zipfile.ZipFile(archive) as z:
        local = z.infolist()[0].header_offset
        payload = local + 30 + sum(struct.unpack_from("<2H", data, local + 26))
        check(data[payload] & 1, "Expected a single final block")
        data[payload] &= 0xfe
        local = z.infolist()[1].header_offset
        central = z.start_dir + 46 + sum(struct.unpack_from("<3H", data, z.start_dir + 28))
        for crc, size in [(local + 14, local + 22), (central + 16, central + 24)]:
            struct.pack_into("<I", data, crc, zlib.crc32(body))
            struct.pack_into("<I", data, size, len(body))
    archive.write_bytes(data)
    for threads in (1, 8):
        run(cli, threads, "t", "-q", archive, code=2)
        with tempfile.TemporaryDirectory(dir=root) as folder:
            run(cli, threads, "x", "-q", "-y", f"-o:{folder}", archive, code=2)
            verify_dir(Path(folder), {"ok.bin": hashlib.sha256(body).hexdigest()}, times=False)


def verify_dir(folder, wanted, times=True):
    actual = {}
    for p in folder.rglob("*"):
        if not p.is_file():
            continue
        key = unicodedata.normalize("NFC", p.relative_to(folder).as_posix())
        check(not p.is_symlink() and key not in actual, f"Ambiguous file {key}")
        actual[key] = digest(p)
        if times:
            check(abs(p.stat().st_mtime - TIME) <= 1, f"Timestamp mismatch {key}")
    check(actual == wanted, "Mismatching output paths or hashes")


def run(cli, threads, *args, code=0, measure=False):
    env = os.environ.copy()
    env.pop("BINZIP_THREADS", None)
    if threads:
        env["BINZIP_THREADS"] = str(threads)
    cmd = [str(cli), *map(str, args)]
    peak = 0
    if measure and sys.platform == "darwin":
        cmd[:0] = ["/usr/bin/time", "-l"]
        env["LC_ALL"] = "C"
    with tempfile.TemporaryFile() as log:
        with subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                              env=env, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)) as child:
            try:
                if measure and os.name == "nt":
                    import psutil
                    # PeakWorkingSetSize includes the runtime, decoder and in-flight files.
                    # Read the OS high-water mark until just before this child exits.
                    process = psutil.Process(child.pid)
                    until = time.monotonic() + 180
                    while child.poll() is None:
                        if time.monotonic() > until:
                            raise subprocess.TimeoutExpired(cmd, 180)
                        try:
                            peak = max(peak, process.memory_info().peak_wset)
                        except psutil.NoSuchProcess:
                            break
                        time.sleep(0.01)
                child.wait(timeout=180)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
        log.seek(0)
        output = log.read().decode("utf-8", errors="replace")
    check(child.returncode == code, f"Unexpected exit {child.returncode} for {args[0]}: {output[-500:]}")
    if measure and sys.platform == "darwin":
        m = re.search(r"(\d+)\s+maximum resident set size", output)
        check(m is not None, "Missing macOS peak RSS")
        peak = int(m.group(1))
    if measure:
        check(peak > 0, "Missing memory sample")
    return peak


def collisions(base, cli, threads):
    file = base / "flatten.zip"
    with zipfile.ZipFile(file, "w", compression=zipfile.ZIP_DEFLATED) as z:
        for i in range(5):
            z.writestr(f"folder-{i}/duplicate.txt", bytes([65 + i]) * (200000 + i))
    for action in ("aos", "aoa", "aou"):
        out = base / f"{threads}-{action}"
        out.mkdir()
        target = out / "duplicate.txt"
        target.write_bytes(b"existing")
        run(cli, threads, "e", "-q", "-" + action, f"-o:{out}", file)
        wanted = {target.name: b"E" * 200004 if action == "aoa" else b"existing"}
        if action == "aou":
            wanted.update({f"duplicate ({i + 2}).txt": bytes([65 + i]) * (200000 + i) for i in range(5)})
        check({p.name: p.read_bytes() for p in out.iterdir()} == wanted, f"Overwrite order for {action}")


def preserve_directory(base, cli):
    archive = base / "collision.zip"
    with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr("taken", b"replacement" * 5000)
        z.writestr("valid.txt", b"complete" * 6000)
    for threads in (1, 8):
        out = base / f"dir-collision-{threads}"
        target = out / "taken"
        target.mkdir(parents=True)
        (target / "original.txt").write_bytes(b"keep")
        run(cli, threads, "x", "-q", "-y", f"-o:{out}", archive, code=2)
        check(target.is_dir() and (target / "original.txt").read_bytes() == b"keep",
              "File overwrite damaged an existing directory")
        check((out / "valid.txt").read_bytes() == b"complete" * 6000, "Next entry was not completed")
        check(set(out.iterdir()) == {target, out / "valid.txt"}, "Replacement left temporary data behind")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--measure", action="store_true")
    args = parser.parse_args()
    cli = args.binary.resolve(strict=True)
    if args.measure and sys.platform != "darwin" and os.name != "nt":
        parser.error("--measure is available on Windows and macOS")
    if args.measure and os.name == "nt":
        try:
            import psutil
        except ImportError:
            parser.error("Windows --measure needs psutil")
    report = dict(binary=binaries(cli), platform=platform.system(), measured=args.measure, passed=[], complete=False)
    args.output.parent.mkdir(parents=True, exist_ok=True)

    def save(label=None):
        if label:
            report["passed"].append(label)
            print("PASS", label, flush=True)
        args.output.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")

    save()
    with tempfile.TemporaryDirectory(prefix="binzip-read-") as tmp:
        root = Path(tmp)
        check(shutil.disk_usage(root).free >= (2 << 30), "ZIP extraction validation needs 2 GiB free")
        file = root / "members.zip"
        expected, total = make_zip(file)
        report.update(input_bytes=total, files=len(expected), archive_sha256=digest(file),
                      manifest_sha256=hashlib.sha256(json.dumps(expected, sort_keys=True).encode()).hexdigest())
        if args.measure:
            report["peak_metric"] = ("max RSS via /usr/bin/time -l" if sys.platform == "darwin"
                                     else "PeakWorkingSetSize queried at 10 ms intervals")
            report["peak_bytes"] = {}
        for threads in (1, 2, 8, 64, 0):
            label = str(threads) if threads else "default"
            check_peak = run(cli, threads, "t", "-q", file, measure=args.measure)
            with tempfile.TemporaryDirectory(dir=root) as folder:
                write_peak = run(cli, threads, "x", "-q", "-y", f"-o:{folder}", file, measure=args.measure)
                verify_dir(Path(folder), expected)
            if args.measure:
                report["peak_bytes"][label] = {"test": check_peak, "extract": write_peak}
            save(f"{label} threads, test and extract, paths, contents and mtimes")
            collisions(root, cli, threads)
            save(f"{label} threads, flatten with skip, overwrite and rename")
        selected = {k: v for k, v in expected.items() if k.startswith("자료-1/")}
        with tempfile.TemporaryDirectory(dir=root) as folder:
            run(cli, 8, "x", "-q", "-y", f"-o:{folder}", file, "자료-1")
            verify_dir(Path(folder), selected)
        save("Selected folder only")
        broken = root / "bad.zip"
        bad = corrupt_crc(file, broken)
        run(cli, 8, "t", "-q", broken, code=2)
        with tempfile.TemporaryDirectory(dir=root) as folder:
            run(cli, 8, "x", "-q", "-y", f"-o:{folder}", broken, code=2)
            verify_dir(Path(folder), {k: v for k, v in expected.items() if k != bad})
        save("Bad CRC fails test and extraction, all other files complete")
        with tempfile.TemporaryDirectory(dir=root) as folder:
            preserved = Path(folder) / bad
            preserved.parent.mkdir(parents=True)
            preserved.write_bytes(b"preserve")
            run(cli, 8, "x", "-q", "-aos", f"-o:{folder}", broken)
            verify_dir(Path(folder), {**expected, bad: hashlib.sha256(b"preserve").hexdigest()}, times=False)
        save("Skipped damaged member keeps the existing file")
        for threads in (1, 8):
            with tempfile.TemporaryDirectory(dir=root) as folder:
                preserved = Path(folder) / bad
                preserved.parent.mkdir(parents=True)
                preserved.write_bytes(b"preserve")
                run(cli, threads, "x", "-q", "-y", f"-o:{folder}", broken, code=2)
                verify_dir(Path(folder), {**expected, bad: hashlib.sha256(b"preserve").hexdigest()}, times=False)
                run(cli, threads, "x", "-q", "-y", f"-o:{folder}", file)
                verify_dir(Path(folder), expected)
            save(f"{threads} threads, failed overwrite preserves original and valid retry replaces it")
        check_deflate_end(root, cli)
        save("Deflate end marker and extra output checked even with matching CRC")
        preserve_directory(root, cli)
        save("Overwriting a folder with a file preserves the folder, reports an error and continues")
    check(binaries(cli) == report["binary"], "Engine changed during test")
    report["complete"] = True
    save()


if __name__ == "__main__":
    main()
