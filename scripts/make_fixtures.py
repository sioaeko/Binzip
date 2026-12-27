#!/usr/bin/env python3
"""Generates interoperability fixtures for BinzipEngine tests using independent tools
(Python's zipfile/tarfile/gzip/bz2/lzma, bsdtar and 7-Zip). The generated files are
committed so the test suite runs anywhere without these tools.

Usage: python3 -I scripts/make_fixtures.py Tests/BinzipEngineTests/Fixtures
"""
import bz2
import gzip
import io
import lzma
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

out = os.path.abspath(sys.argv[1])
os.makedirs(out, exist_ok=True)


def prng_bytes(n, seed=12345):
    x = seed
    b = bytearray(n)
    for i in range(n):
        x ^= (x << 13) & 0xFFFFFFFFFFFFFFFF
        x ^= x >> 7
        x ^= (x << 17) & 0xFFFFFFFFFFFFFFFF
        b[i] = x & 0xFF
    return bytes(b)


def text(n):
    words = ["archive", "binzip", "압축", "deflate", "the", "quick", "brown", "fox", "한글", "파일", "0123456789", "\n"]
    parts = []
    size = 0
    x = 88172645463325252
    while size < n:
        x ^= (x << 13) & 0xFFFFFFFFFFFFFFFF
        x ^= x >> 7
        x ^= (x << 17) & 0xFFFFFFFFFFFFFFFF
        w = (words[x % len(words)] + (" " if x & 0x30 else str(x % 1000) + " ")).encode()
        parts.append(w)
        size += len(w)
    return b"".join(parts)[:n]


def x86ish(n):
    # data with many E8/E9 call patterns so the BCJ filter does real work
    b = bytearray(prng_bytes(n, 99))
    for i in range(0, n - 5, 37):
        b[i] = 0xE8
        b[i + 4] = 0x00
    return bytes(b)


TEXT = text(200_000)
RANDOM = prng_bytes(65_536)
KOREAN = "안녕하세요, 반갑습니다.\n".encode() * 50

# source tree used for archive fixtures
src = tempfile.mkdtemp()
tree = os.path.join(src, "tree")
os.makedirs(os.path.join(tree, "sub", "깊은 폴더"))
os.makedirs(os.path.join(tree, "empty"))
open(os.path.join(tree, "text.txt"), "wb").write(TEXT)
open(os.path.join(tree, "sub", "random.bin"), "wb").write(RANDOM)
open(os.path.join(tree, "sub", "깊은 폴더", "한글.txt"), "wb").write(KOREAN)
open(os.path.join(tree, "zero.txt"), "wb").write(b"")

open(os.path.join(out, "text.txt"), "wb").write(TEXT)
open(os.path.join(out, "random.bin"), "wb").write(RANDOM)
open(os.path.join(out, "korean.txt"), "wb").write(KOREAN)
open(os.path.join(out, "x86.bin"), "wb").write(x86ish(100_000))

# --- single stream codecs -----------------------------------------------------------
open(os.path.join(out, "text.txt.bz2"), "wb").write(bz2.compress(TEXT, 9))
open(os.path.join(out, "multi.txt.bz2"), "wb").write(bz2.compress(TEXT[:1000]) + bz2.compress(TEXT[1000:5000]))
open(os.path.join(out, "text.txt.gz"), "wb").write(gzip.compress(TEXT, 9))
open(os.path.join(out, "multi.txt.gz"), "wb").write(gzip.compress(TEXT[:1000]) + gzip.compress(TEXT[1000:5000]))
open(os.path.join(out, "text.txt.xz"), "wb").write(lzma.compress(TEXT, check=lzma.CHECK_CRC64))
open(os.path.join(out, "crc32.txt.xz"), "wb").write(lzma.compress(TEXT, check=lzma.CHECK_CRC32))
open(os.path.join(out, "sha256.txt.xz"), "wb").write(lzma.compress(TEXT, check=lzma.CHECK_SHA256))
open(os.path.join(out, "multi.txt.xz"), "wb").write(lzma.compress(TEXT[:3000]) + lzma.compress(TEXT[3000:9000]))
open(os.path.join(out, "x86.bin.xz"), "wb").write(lzma.compress(x86ish(100_000), filters=[
    {"id": lzma.FILTER_X86}, {"id": lzma.FILTER_LZMA2, "preset": 6}]))
open(os.path.join(out, "delta.bin.xz"), "wb").write(lzma.compress(RANDOM, filters=[
    {"id": lzma.FILTER_DELTA, "dist": 4}, {"id": lzma.FILTER_LZMA2, "preset": 1}]))
open(os.path.join(out, "text.txt.lzma"), "wb").write(lzma.compress(TEXT, format=lzma.FORMAT_ALONE))

# --- ZIP (Python zipfile) ------------------------------------------------------------
for name, method in [("deflate", zipfile.ZIP_DEFLATED), ("stored", zipfile.ZIP_STORED),
                     ("bzip2", zipfile.ZIP_BZIP2), ("lzma", zipfile.ZIP_LZMA)]:
    with zipfile.ZipFile(os.path.join(out, f"py_{name}.zip"), "w", method) as z:
        for root, dirs, files in os.walk(tree):
            for d in sorted(dirs):
                z.write(os.path.join(root, d), os.path.relpath(os.path.join(root, d), src))
            for f in sorted(files):
                z.write(os.path.join(root, f), os.path.relpath(os.path.join(root, f), src))

# --- ZIP / 7z via bsdtar --------------------------------------------------------------
bsdtar = shutil.which("bsdtar") or "/opt/homebrew/opt/libarchive/bin/bsdtar"
env = dict(os.environ, LC_ALL="en_US.UTF-8")


def run(cmd, cwd=src, extra_env=None):
    e = dict(env)
    if extra_env:
        e.update(extra_env)
    subprocess.run(cmd, cwd=cwd, check=True, env=e, stdout=subprocess.DEVNULL)


run([bsdtar, "--format", "zip", "--options", "zip:hdrcharset=CP949", "-cf", os.path.join(out, "cp949.zip"), "tree"])
run([bsdtar, "--format", "zip", "--options", "zip:encryption=zipcrypt", "--passphrase", "secret",
     "-cf", os.path.join(out, "zipcrypto.zip"), "tree"])
run([bsdtar, "--format", "zip", "--options", "zip:encryption=aes256", "--passphrase", "비밀번호",
     "-cf", os.path.join(out, "aes256.zip"), "tree"])

# --- 7-Zip ----------------------------------------------------------------------------
z7 = shutil.which("7zz") or shutil.which("7z")
if z7:
    def seven(name, *args):
        path = os.path.join(out, name)
        if os.path.exists(path):
            os.remove(path)
        run([z7, "a", "-bd", *args, path, "tree"])
    seven("7z_lzma2.7z", "-m0=lzma2", "-mx=5")
    seven("7z_lzma.7z", "-m0=lzma", "-mx=5")
    seven("7z_bzip2.7z", "-m0=bzip2")
    seven("7z_deflate.7z", "-m0=deflate")
    seven("7z_copy.7z", "-m0=copy")
    seven("7z_nonsolid.7z", "-ms=off")
    seven("7z_bcj.7z", "-m0=bcj", "-m1=lzma2", "-mf=off")
    seven("7z_aes.7z", "-psecret")
    seven("7z_aes_header.7z", "-psecret", "-mhe=on")
    # PPMd (variant H): default, tiny memory (forces model restarts) and order 2
    ppmd_dir = tempfile.mkdtemp()
    os.makedirs(os.path.join(ppmd_dir, "tree"))
    for f in ["text.txt", "random.bin", "korean.txt"]:
        shutil.copy(os.path.join(out, f), os.path.join(ppmd_dir, "tree", f))
    with open(os.path.join(ppmd_dir, "tree", "big.txt"), "wb") as big:
        for _ in range(5):
            big.write(TEXT)
        big.write(open(os.path.join(out, "x86.bin"), "rb").read())
    for name, method in [("ppmd.7z", "PPMd"), ("ppmd_small.7z", "PPMd:mem=1m:o=32"), ("ppmd_o2.7z", "PPMd:o=2")]:
        target = os.path.join(out, name)
        if os.path.exists(target):
            os.remove(target)
        run([z7, "a", "-bd", "-m0=" + method, target, "tree"], cwd=ppmd_dir)
    shutil.rmtree(ppmd_dir)
    seven("7z_zip_aes.zip", "-tzip", "-psecret", "-mem=AES256")
    seven("7z_zip_deflate64.zip", "-tzip", "-mm=deflate64")
    # split volumes
    for f in os.listdir(out):
        if f.startswith("split.7z"):
            os.remove(os.path.join(out, f))
    run([z7, "a", "-bd", "-v50k", "-m0=copy", os.path.join(out, "split.7z"), "tree"])
    # BCJ2 (x86 branch converter with 4 streams) on an executable-like file
    bcj2_dir = tempfile.mkdtemp()
    shutil.copy(os.path.join(out, "x86.bin"), os.path.join(bcj2_dir, "x86.exe"))
    bcj2 = os.path.join(out, "7z_bcj2.7z")
    if os.path.exists(bcj2):
        os.remove(bcj2)
    run([z7, "a", "-bd", "-mf=BCJ2", bcj2, "x86.exe"], cwd=bcj2_dir)
    shutil.rmtree(bcj2_dir)

# --- TAR (Python tarfile) ---------------------------------------------------------------
for fmt_name, fmt in [("ustar", tarfile.USTAR_FORMAT), ("gnu", tarfile.GNU_FORMAT), ("pax", tarfile.PAX_FORMAT)]:
    with tarfile.open(os.path.join(out, f"{fmt_name}.tar"), "w", format=fmt) as t:
        t.add(tree, arcname="tree")
        if fmt != tarfile.USTAR_FORMAT:
            long_name = "tree/" + "very_long_directory_name_" * 5 + "/file.txt"
            info = tarfile.TarInfo(long_name)
            info.size = 5
            t.addfile(info, io.BytesIO(b"hello"))
with tarfile.open(os.path.join(out, "tree.tar.gz"), "w:gz", format=tarfile.PAX_FORMAT) as t:
    t.add(tree, arcname="tree")
with tarfile.open(os.path.join(out, "tree.tar.bz2"), "w:bz2", format=tarfile.PAX_FORMAT) as t:
    t.add(tree, arcname="tree")
with tarfile.open(os.path.join(out, "tree.tar.xz"), "w:xz", format=tarfile.PAX_FORMAT) as t:
    t.add(tree, arcname="tree")

shutil.rmtree(src)
print("fixtures written to", out)
