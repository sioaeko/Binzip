#!/bin/sh
# Generates the RAR test fixtures in Tests/BinzipEngineTests/Fixtures/rar with RARLAB's own
# command line archivers (used as black boxes only). The generated archives are committed so
# the test suite runs without these tools.
#
#   RAR5=/path/to/rar-7.x RAR4=/path/to/rar-6.x sh scripts/make_rar_fixtures.sh
#
# RAR 7 no longer writes the RAR 4.x format, so the RAR4 fixtures need RAR 6.x (`-ma4`).
# Both are available from https://www.rarlab.com/download.htm (trial versions).
set -eu

root=$(cd "$(dirname "$0")/.." && pwd)
fx="$root/Tests/BinzipEngineTests/Fixtures"
out="$fx/rar"
RAR5=${RAR5:-rar}
RAR4=${RAR4:-rar}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Input tree: the shared fixture files plus directories, an empty file and a Korean name.
src="$work/src"
mkdir -p "$src/tree/sub/deeper" "$src/tree/empty_dir"
cp "$fx/text.txt" "$fx/random.bin" "$fx/x86.bin" "$src/"
cp "$fx/korean.txt" "$src/tree/한글.txt"
head -c 3000 "$fx/text.txt" > "$src/tree/sub/small.txt"
head -c 777 "$fx/random.bin" > "$src/tree/sub/deeper/tail.bin"
: > "$src/tree/empty.txt"
mkdir -p "$src/links"
echo "link target" > "$src/links/target.txt"
ln -s target.txt "$src/links/symlink.txt"
printf 'Binzip RAR fixture comment\n' > "$work/comment.txt"
# Synthetic inputs that make RAR choose its filters: x86-like code with E8/E9 rel32 calls
# (E8E9 filter) and 16 bit stereo samples (RAR 3.x audio filter).
python3 -I - "$src" <<'PY'
import math, random, struct, sys
out = sys.argv[1]
r = random.Random(7)
targets = [r.randrange(0, 60000) for _ in range(300)]
filler = [b"\x55\x48\x89\xe5", b"\x48\x83\xec\x20", b"\x8b\x45\xfc", b"\x89\xc7", b"\x5d\xc3", b"\x31\xc0", b"\x48\x8d\x3d", b"\x0f\x1f\x40\x00"]
code = bytearray()
while len(code) < 60000:
    for _ in range(r.randrange(1, 4)):
        code += r.choice(filler)
    op = 0xE8 if r.random() < 0.6 else 0xE9
    rel = (r.choice(targets) - (len(code) + 5)) & 0xFFFFFFFF
    code += bytes([op]) + rel.to_bytes(4, "little")
open(out + "/synth_x86.bin", "wb").write(bytes(code[:60000]))
wave = b"".join(struct.pack("<hh", int(8000 * math.sin(i / 20)), int(6000 * math.cos(i / 33))) for i in range(20000))
open(out + "/wave.raw", "wb").write(wave)
PY

rm -rf "$out"
mkdir -p "$out"
cd "$src"
# Paths are stored relative to $src.
common="-idq -y -r"

# --- RAR 5.0 format -------------------------------------------------------------------
"$RAR5" a $common -m0 -z"$work/comment.txt" "$out/rar5_store.rar" random.bin tree
"$RAR5" a $common -m3 "$out/rar5_normal.rar" text.txt random.bin tree
"$RAR5" a $common -m5 -md4m "$out/rar5_best.rar" text.txt x86.bin
"$RAR5" a $common -m1 "$out/rar5_fastest.rar" text.txt
"$RAR5" a $common -m3 -s "$out/rar5_solid.rar" text.txt random.bin tree
"$RAR5" a $common -m3 -htb "$out/rar5_blake2.rar" text.txt tree
"$RAR5" a $common -m3 -mce+ "$out/rar5_x86.rar" x86.bin
"$RAR5" a $common -m3 "$out/rar5_e8e9.rar" synth_x86.bin
"$RAR5" a $common -m3 -ol "$out/rar5_links.rar" links
"$RAR5" a $common -m3 -mc4d+ "$out/rar5_delta.rar" random.bin text.txt
"$RAR5" a $common -m3 -ptest1234 "$out/rar5_aes.rar" text.txt random.bin
"$RAR5" a $common -m3 -hptest1234 "$out/rar5_aes_headers.rar" text.txt tree
"$RAR5" a $common -m3 -v40k "$out/rar5_split.rar" text.txt random.bin
"$RAR5" a $common -m3 -s -v30k "$out/rar5_solid_split.rar" text.txt tree
"$RAR5" a $common -m3 -ptest1234 -v30k "$out/rar5_aes_split.rar" text.txt

# --- RAR 4.x format (RAR 2.9 / 3.x compression) ----------------------------------------
"$RAR4" a $common -ma4 -m0 -z"$work/comment.txt" "$out/rar4_store.rar" random.bin tree
"$RAR4" a $common -ma4 -m3 -mc- "$out/rar4_normal.rar" text.txt random.bin tree
"$RAR4" a $common -ma4 -m5 -mc- "$out/rar4_best.rar" text.txt x86.bin
"$RAR4" a $common -ma4 -m3 -mc- -s "$out/rar4_solid.rar" text.txt random.bin tree
"$RAR4" a $common -ma4 -m3 -mce+ "$out/rar4_x86.rar" x86.bin
"$RAR4" a $common -ma4 -m3 -mc4d+ "$out/rar4_delta.rar" text.txt
"$RAR4" a $common -ma4 -m3 "$out/rar4_e8e9.rar" synth_x86.bin
"$RAR4" a $common -ma4 -m3 -mca+ "$out/rar4_audio.rar" wave.raw
"$RAR4" a $common -ma4 -m3 -ol "$out/rar4_links.rar" links
"$RAR4" a $common -ma4 -m3 -mct+ "$out/rar4_ppmd.rar" text.txt
"$RAR4" a $common -ma4 -m3 -mc- -ptest1234 "$out/rar4_aes.rar" text.txt random.bin
"$RAR4" a $common -ma4 -m3 -mc- -hptest1234 "$out/rar4_aes_headers.rar" text.txt tree
"$RAR4" a $common -ma4 -m3 -mc- -vn -v40k "$out/rar4_split.rar" text.txt random.bin
"$RAR4" a $common -ma4 -m3 -mc- -s -ptest1234 -v30k "$out/rar4_aes_solid_split.rar" text.txt tree

ls -l "$out"

# True color (RGB) RarVM filter: a 24-bit gradient bitmap with true color mode forced.
python3 -I - "$work/image.bmp" <<'PY'
import math, struct, sys
w, h = 320, 200
row = (w * 3 + 3) & ~3
pix = bytearray()
for y in range(h):
    r = bytearray()
    for x in range(w):
        r += bytes(((int(128 + 120 * math.sin(x / 23.0))) & 255, (x * 255 // w) & 255, (y * 255 // h + x // 7) & 255))
    pix += r + b"\0" * (row - w * 3)
hdr = b"BM" + struct.pack("<IHHI", 54 + len(pix), 0, 0, 54) + struct.pack("<IiiHHIIiiII", 40, w, h, 1, 24, 0, len(pix), 2835, 2835, 0, 0)
open(sys.argv[1], "wb").write(hdr + pix)
PY
rm -f "$out/rar4_rgb.rar"
(cd "$work" && "$RAR4" a -idq -ma4 -mcc+ -m5 "$out/rar4_rgb.rar" image.bmp)
