#!/usr/bin/env python3
"""Extract the plain interoperability corpus with macOS system tools.

Use a producer directory made by verify-bandizip-formats.py prepare/create.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import unicodedata
import zipfile


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def snapshot(root):
    result = {}
    for file in root.rglob("*"):
        name = unicodedata.normalize("NFC", file.relative_to(root).as_posix())
        if file.is_symlink() or name in result:
            raise ValueError(f"Unexpected path {name!r}")
        result[name] = "dir" if file.is_dir() else digest(file)
    return result


def verify(case, base, expected_tree):
    archive = (base / case["entry"]).resolve(strict=True)
    if not archive.is_relative_to((base / "archives").resolve()):
        raise ValueError(f"Unexpected archive path {archive}")
    checksum = digest(archive)
    if case["volumes"] != {archive.name: checksum} or case["create"]["code"] != 0:
        raise ValueError(f"Changed or incomplete archive {archive}")
    entry = dict(name=case["name"], archive_sha256=checksum, producer=case["producer_files_sha256"], results=[])
    if case["format"] == "zip":
        with zipfile.ZipFile(archive) as file:
            entry["unicode_hosts"] = sorted({i.create_system for i in file.infolist() if not i.filename.isascii()})
    single = case["format"] in ("gz", "bz2", "xz")
    expected = {case["source"]: digest(base / "inputs" / case["source"])} if single else expected_tree
    programs = ["gzip"] if single else ["tar"]
    if case["format"] == "zip":
        programs += ["unzip", "ditto"]
    for tool in programs:
        with tempfile.TemporaryDirectory(prefix="binzip-native-") as tmp:
            dest = Path(tmp)
            args = {
                "tar": ["-xf", archive, "-C", dest],
                "ditto": ["-x", "-k", archive, dest],
                "unzip": ["-q", archive, "-d", dest],
                "gzip": ["-cd", archive],
            }
            proc = subprocess.run(["/usr/bin/" + tool, *args[tool]], env=dict(os.environ, LC_ALL="en_US.UTF-8"),
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=180)
            if single:
                actual = {case["source"]: hashlib.sha256(proc.stdout).hexdigest()}
            else:
                actual = snapshot(dest)
            status = proc.returncode == 0 and actual == expected
            row = dict(tool="/usr/bin/" + tool, exit_code=proc.returncode, passed=status,
                       matched_files=sum(v != "dir" and actual.get(k) == v for k, v in expected.items()))
            if not status:
                row["difference"] = sorted(k for k in actual.keys() | expected.keys() if actual.get(k) != expected.get(k))
                print(case["name"], tool, proc.returncode, proc.stderr[-250:], row["difference"][:4], flush=True)
            entry["results"].append(row)
    return entry


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("This verifier requires macOS")
    base = args.base.resolve(strict=True)
    manifest = json.loads((base / "inputs/tree-manifest.json").read_text(encoding="utf-8"))
    tree = {"tree": "dir", **{"tree/" + k: v for k, v in manifest.items()}}
    if snapshot(base / "inputs/tree") != manifest:
        raise ValueError("Tree manifest does not match the input files")
    cases = json.loads((base / "creation-results.json").read_text(encoding="utf-8"))
    names = {f"{fmt}-l{level}" for fmt in ("zip", "7z", "tgz", "tbz", "txz", "gz", "bz2", "xz")
             for level in (0, 1, 6, 9)}
    names.update({"tar-l6", "gz-empty", "bz2-empty", "xz-empty", "7z-nonsolid-l0", "7z-nonsolid-l6", "7z-nonsolid-l9"})
    chosen = [c for c in cases if c["name"] in names]
    if len(chosen) != len(names) or {c["name"] for c in chosen} != names:
        raise ValueError("Missing or duplicate cases")
    entries = [verify(c, base, tree) for c in chosen]
    checks = [row for entry in entries for row in entry["results"]]
    passed = all(r["passed"] for r in checks)
    data = dict(os=platform.platform(), cases=entries, complete=passed, checks=len(checks),
                matched_files=sum(r["matched_files"] for r in checks))
    args.output.parent.mkdir(exist_ok=True, parents=True)
    args.output.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(f'{base.name} {sum(r["passed"] for r in checks)}/{len(checks)} extractions, {data["matched_files"]} files')
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
