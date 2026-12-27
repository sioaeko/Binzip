#!/usr/bin/env python3
"""Generate deterministic archives, then validate them with the installed Bandizip.

Run prepare/create on each producer OS, copy that producer directory to Windows,
then run verify there. Use exchange on the other OS for Binzip-to-Binzip tests.
No user files or system settings are changed.
"""
import argparse
import hashlib
import json
from pathlib import Path
import random
import subprocess
import time
import unicodedata
import sys
import tempfile

EXT = dict(zip="zip", **{"7z": "7z"}, tar="tar", tgz="tar.gz", tbz="tar.bz2", txz="tar.xz", gz="gz", bz2="bz2", xz="xz")
SINGLE = {"gz", "bz2", "xz"}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def producer_files(exe):
    # Framework-dependent .NET builds can share the same apphost.
    return {p.name: digest(p) for p in (exe, exe.with_suffix(".dll"), exe.with_name("Binzip.Engine.dll"))
            if p.is_file()}


def snapshot(folder):
    result = {}
    for item in sorted(folder.rglob("*")):
        key = unicodedata.normalize("NFC", item.relative_to(folder).as_posix())
        if item.is_symlink() or key in result:
            raise ValueError(f"Unexpected path {key!r}")
        result[key] = "dir" if item.is_dir() else digest(item)
    return result


def run(command, log, timeout=240):
    started = time.monotonic()
    try:
        result = subprocess.run([str(x) for x in command], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                timeout=timeout, creationflags=0x08000000 if __import__('os').name == 'nt' else 0)
        log.write_bytes(result.stdout)
        return dict(code=result.returncode, seconds=round(time.monotonic()-started, 3))
    except subprocess.TimeoutExpired as error:
        log.write_bytes((error.stdout or b'') + b'\nTIMEOUT\n')
        return dict(code="timeout", seconds=timeout)


def prepare(base):
    tree = base / "inputs/tree"
    tree.mkdir(parents=True, exist_ok=True)
    (tree / "empty-folder").mkdir(exist_ok=True)
    nested = tree / "한글 폴더/日本語"
    nested.mkdir(parents=True, exist_ok=True)
    (nested / "문서 😀.txt").write_bytes("한글과 日本語 archive\n".encode()*1200)
    (tree / "zero.bin").write_bytes(b"")
    (tree / "one.bin").write_bytes(b"A")
    (tree / ("long-" + "x"*110 + ".txt")).write_bytes(b"long path\n"*300)
    for size in (65535, 65536, 1048577):
        (tree / f"random-{size}.bin").write_bytes(random.Random(size).randbytes(size))
    (tree / "repeat.bin").write_bytes(b"0123456789ABCDEF"*131073)
    for seed in (24, 73, 230, 289, 302, 308, 390):
        r = random.Random(seed+8000)
        n, size = r.randint(2, 256), r.randint(300, 35000)
        weights = [1+r.randrange(2**r.randrange(1, 17)) for _ in range(n)]
        (tree / f"skew-{seed}.bin").write_bytes(bytes(r.choices(range(n), weights=weights, k=size)))
    single = base / "inputs/payload.bin"
    single.write_bytes(b"stream-content\n"*70000 + random.Random(52).randbytes(1048577)
                       + (tree / "skew-308.bin").read_bytes())
    (base / "inputs/empty.bin").write_bytes(b"")
    (base / "inputs/tree-manifest.json").write_text(json.dumps(snapshot(tree), ensure_ascii=False, indent=2), encoding="utf-8")
    cases = []
    def case(name, fmt, options=None, password=None, source=None):
        cases.append(dict(name=name, format=fmt, options=options or [], password=password,
                          source=source or ("payload.bin" if fmt in SINGLE else "tree")))
    for fmt in EXT:
        for level in ([6] if fmt == "tar" else [0, 1, 6, 9]):
            case(f"{fmt}-l{level}", fmt, [f"-l:{level}"])
    for fmt in sorted(SINGLE):
        case(f"{fmt}-empty", fmt, source="empty.bin")
    for level in (0, 6, 9):
        case(f"7z-nonsolid-l{level}", "7z", [f"-l:{level}", "-ms:off"])
    for pw_name, pw in [("ascii", "test-password"), ("unicode", "암호日本語42")]:
        for header in (False, True):
            for solid in (False, True):
                options = [f"-p:{pw}"] + ([] if solid else ["-ms:off"]) + (["-mhe"] if header else [])
                case(f"7z-{pw_name}-header{int(header)}-solid{int(solid)}", "7z", options, pw)
        for encryption in ("aes128", "aes256", "zipcrypto"):
            case(f"zip-{encryption}-{pw_name}", "zip", [f"-enc:{encryption}", f"-p:{pw}"], pw)
    for fmt in ("zip", "7z", "tar", "tgz", "tbz", "txz"):
        case(f"{fmt}-split", fmt, ["-v:128k"])
    case("7z-header-split", "7z", ["-v:128k", "-p:test-password", "-mhe"], "test-password")
    case("7z-nonsolid-split", "7z", ["-v:128k", "-ms:off"])
    for encryption in ("aes256", "zipcrypto"):
        case(f"zip-{encryption}-split", "zip", ["-v:128k", f"-enc:{encryption}", "-p:test-password"], "test-password")
    (base / "cases.json").write_text(json.dumps(cases, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"Prepared {len(cases)} cases; {len(snapshot(tree))} tree entries", flush=True)


def create(base, exe):
    cases = json.loads((base / "cases.json").read_text(encoding="utf-8"))
    results = []
    files = producer_files(exe)
    for index, case in enumerate(cases):
        folder = base / "archives" / case["name"]
        folder.mkdir(parents=True, exist_ok=True)
        source = base / "inputs" / case["source"]
        name = source.name if case["format"] in SINGLE else "tree"
        archive = folder / (name + "." + EXT[case["format"]])
        saved = folder / "creation.json"
        if saved.exists():
            result = json.loads(saved.read_text(encoding="utf-8"))
            if result.get("producer_files_sha256", {exe.name: result["producer_exe_sha256"]}) != files:
                raise RuntimeError("Producer changed; use a fresh output directory")
            for volume, expected_hash in result["volumes"].items():
                if digest(folder / volume) != expected_hash:
                    raise RuntimeError("Previously generated archive changed; use a fresh output directory")
        else:
            result = dict(case)
            result["create"] = run([exe, "a", "-q", f'-fmt:{case["format"]}', *case["options"], archive, source], folder / "create.log")
            volumes = sorted(p for p in folder.iterdir() if p.name not in ("create.log", "creation.json"))
            first = archive if archive.exists() else Path(str(archive) + ".001")
            result.update(entry=first.relative_to(base).as_posix(),
                          volumes={p.name: digest(p) for p in volumes if p.is_file()}, producer_exe_sha256=files[exe.name],
                          producer_files_sha256=files)
            saved.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        results.append(result)
        print(f'{index+1}/{len(cases)} CREATE {case["name"]} {result["create"]["code"]}', flush=True)
        (base / "creation-results.json").write_text(json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8")


    if producer_files(exe) != files:
        raise RuntimeError("Producer changed during the run")


def verify(base, bz=None, reader=None):
    if (bz is None) == (reader is None):
        raise ValueError("Choose exactly one reader")
    files = producer_files(reader) if reader else None
    report = "exchange-results.json" if reader else "verification-results.json"
    results = []
    for case in json.loads((base / "creation-results.json").read_text(encoding="utf-8")):
        result = dict(case)
        archive = base / case["entry"]
        folder = archive.parent
        if not archive.resolve().is_relative_to((base / "archives").resolve()):
            raise ValueError("Unexpected test archive path")
        if result["create"]["code"] != 0:
            result["status"] = "CREATE_FAILED"
        else:
            for name, expected in case["volumes"].items():
                if Path(name).name != name or digest(folder / name) != expected:
                    raise ValueError(f"Archive changed in transit: {name}")
            # Always perform a fresh test and extraction. Previously extracted files
            # or cached PASS results must not conceal failures in a later run.
            folder = Path(tempfile.mkdtemp(prefix="verify-", dir=folder))
            saved = folder / "verification.json"
            result["verification_directory"] = folder.relative_to(base).as_posix()
            pw = [f'-p:{case["password"]}'] if case["password"] else []
            destination = folder / "extracted"
            if reader:
                result["reader_files_sha256"] = files
                result["test"] = run([reader, "t", "-q", *pw, archive], folder / "binzip-test.log")
                result["extract"] = run([reader, "x", "-q", "-y", *pw, f"-o:{destination}", archive],
                                        folder / "binzip-extract.log")
            else:
                result["bandizip_exe_sha256"] = digest(bz)
                result["test"] = run([bz, "t", *pw, archive], folder / "bandizip-test.log")
                result["extract"] = run([bz, "x", "-y", *pw, f"-o:{destination}", archive], folder / "bandizip-extract.log")
            # .001 may first produce the joined archive; compressed TAR may then
            # expose a TAR. Test and extract every wrapper with Bandizip itself.
            result["wrapper_steps"] = []
            if bz and case["format"] in ("tar", "tgz", "tbz", "txz"):
                for step in range(1, 4):
                    children = list(destination.iterdir()) if destination.exists() else []
                    if len(children) != 1 or not children[0].is_file() or children[0].name not in (
                            "tree.tar", "tree.tar.gz", "tree.tar.bz2", "tree.tar.xz"):
                        break
                    inner = folder / f"wrapper-{step}-extracted"
                    tested = run([bz, "t", children[0]], folder / f"bandizip-wrapper-{step}-test.log")
                    extracted = run([bz, "x", "-y", f"-o:{inner}", children[0]], folder / f"bandizip-wrapper-{step}-extract.log")
                    result["wrapper_steps"].append(dict(archive=children[0].name, test=tested, extract=extracted))
                    destination = inner
            if case["format"] in SINGLE:
                if case["source"] not in ("empty.bin", "payload.bin"):
                    raise ValueError("Unexpected single-stream source")
                expected = {case["source"]: digest(base / "inputs" / case["source"])}
            else:
                expected = {"tree": "dir", **{"tree/"+k: v for k, v in json.loads((base / "inputs/tree-manifest.json").read_text(encoding="utf-8")).items()}}
            actual = snapshot(destination) if destination.exists() else {}
            result["missing"] = sorted(set(expected)-set(actual))
            result["extra"] = sorted(set(actual)-set(expected))
            result["mismatched"] = sorted(k for k in set(expected)&set(actual) if expected[k] != actual[k])
            result["matched_files"] = sum(v != "dir" and actual.get(k) == v for k, v in expected.items())
            good = all(result[k]["code"] == 0 for k in ("test", "extract", "inner_test", "inner_extract") if k in result)
            good = good and all(s["test"]["code"] == 0 and s["extract"]["code"] == 0 for s in result["wrapper_steps"])
            result["status"] = "PASS" if good and actual == expected else "FAIL"
            saved.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
        results.append(result)
        print(f'{len(results)} {case["name"]} {result["status"]} {result.get("mismatched",[])} {result.get("missing",[])[:2]}', flush=True)
        (base / report).write_text(json.dumps(results, ensure_ascii=False, indent=2), encoding="utf-8")
    if reader and producer_files(reader) != files:
        raise RuntimeError("Reader changed during the run")
    expected_names = [case["name"] for case in json.loads((base / "cases.json").read_text(encoding="utf-8"))]
    if not results or [case["name"] for case in results] != expected_names:
        raise RuntimeError("Incomplete case list")
    print(json.dumps({s: sum(r["status"] == s for r in results) for s in {r["status"] for r in results}}), flush=True)
    return all(r["status"] == "PASS" for r in results)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stage", choices=["prepare", "create", "verify", "exchange"])
    parser.add_argument("base", type=Path)
    parser.add_argument("--exe", type=Path)
    parser.add_argument("--bz", type=Path, default=Path(r"C:\Program Files\Bandizip\bz.exe"))
    args = parser.parse_args()
    base = args.base.resolve()
    if args.stage in ("create", "exchange") and not args.exe:
        parser.error("--exe is required to create or exchange archives")
    if args.stage == "prepare": prepare(base)
    elif args.stage == "create": create(base, args.exe.resolve())
    elif args.stage == "exchange": sys.exit(0 if verify(base, reader=args.exe.resolve(strict=True)) else 1)
    else: sys.exit(0 if verify(base, args.bz.resolve()) else 1)
