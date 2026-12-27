#!/usr/bin/env python3
"""Guard the archive libraries against new codec packages or helper processes.

This is a narrow dependency check, not a provenance or security audit. System
I/O, language runtimes and platform APIs are allowed. Test tools run separately.
"""
import argparse
import json
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
SWIFT = ROOT / "Sources/BinzipEngine"
CS = ROOT / "Apps/Windows/src/Binzip.Engine"
ALLOWED = {"Foundation", "Darwin", "Glibc", "CoreFoundation", "Musl", "WinSDK"}


def guard_sources(directory, suffix, rules, errors):
    count = 0
    for path in directory.rglob("*." + suffix):
        if {"obj", "bin", ".build"} & set(path.relative_to(directory).parts):
            continue
        count += 1
        for number, line in enumerate(path.read_text(encoding="utf-8-sig").splitlines(), 1):
            line = line.split("//", 1)[0]
            where = f"{path.relative_to(ROOT)}:{number}"
            for pattern, reason in rules:
                if re.search(pattern, line):
                    errors.append(f"{where} {reason}")
            if suffix == "swift":
                for module in re.findall(r"\bimport\s+(\w+)", line):
                    if module not in ALLOWED:
                        errors.append(f"{where} unexpected Swift module {module}")
    if not count:
        errors.append(f"No sources in {directory}")
    print(f"Checked {count} {suffix} source files")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deps", type=Path, help="Also verify a framework-dependent Windows CLI .deps.json")
    args = parser.parse_args()
    errors = []
    package = (ROOT / "Package.swift").read_text(encoding="utf-8")
    if re.search(r"\.(?:package|binaryTarget|systemLibrary|linkedLibrary|linkedFramework)\s*\(", package):
        errors.append("External dependency or linked library in Package.swift")
    guard_sources(SWIFT, "swift", [
        (r"\b(?:Process|NSTask|popen|system|dlopen|posix_spawn)\s*\(", "external process or dynamic library"),
        (r"@_silgen_name\b|\bcompression_(?:encode|decode|stream)_", "external native codec"),
    ], errors)
    if CS.is_dir():
        project = ET.parse(CS / "Binzip.Engine.csproj")
        for node in project.iter():
            if node.tag.split("}")[-1] in {"PackageReference", "ProjectReference", "Reference", "NativeReference", "COMReference"}:
                errors.append(f"Unexpected reference in Binzip.Engine.csproj: {node.attrib}")
        guard_sources(CS, "cs", [
            (r"\bSystem\.IO\.Compression\b|\bSystem\.Formats\.Tar\b", "framework archive codec"),
            (r"\b(?:DllImport|LibraryImport|NativeLibrary|ProcessStartInfo)\b|\bProcess\.Start\s*\(",
             "native dependency or helper process"),
        ], errors)
    if args.deps:
        libraries = json.loads(args.deps.read_text(encoding="utf-8-sig"))["libraries"]
        if {name.split("/")[0] for name in libraries} != {"binzip", "Binzip.Engine"} or any(
                lib["type"] != "project" for lib in libraries.values()):
            errors.append(f"Unexpected CLI runtime dependencies: {sorted(libraries)}")
        print("Windows CLI libraries:", ", ".join(sorted(libraries)))
    if errors:
        sys.exit("\n".join(errors))
    print("PASS archive engine dependency checks")


if __name__ == "__main__":
    main()
