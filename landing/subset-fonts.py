"""Subset the three font families for this page. Requires fonttools[woff]."""
from pathlib import Path
import sys
import zipfile
from fontTools import subset
from fontTools.ttLib import TTFont

site = Path(__file__).resolve().parent
fonts = Path(sys.argv[1])
assets = site / "assets" / "type"
ascii_chars = set(range(32, 127))
sample = site / "assets" / "binzip-sample.zip"

with zipfile.ZipFile(sample) as example:
    content = example.read(example.namelist()[0]).decode("utf-8")
content += "".join((site / file).read_text("utf-8") for file in ("index.html", "main.js", "styles.css"))
glyphs = ascii_chars | set(map(ord, content + "ⓒ©·∙…–—✓×"))

for original, output, chars in [
    ("PretendardVariable.woff2", "sky", glyphs),
    ("Manrope.ttf", "manrope", ascii_chars | {0xb7, 0xa9}),
    ("Gaegu-Bold.ttf", "gaegu", set(map(ord, "눌러서 압축!풀기"))),
]:
    font = TTFont(fonts / original)
    options = subset.Options()
    options.name_IDs = ["*"]
    options.name_languages = ["*"]
    subsetter = subset.Subsetter(options=options)
    subsetter.populate(unicodes=chars)
    subsetter.subset(font)
    if output == "sky":
        # Preserve copyright and license records, retire the reserved font name.
        for record in font["name"].names:
            if record.nameID in (1, 3, 4, 6, 16, 21, 25) or record.nameID >= 256:
                name = record.toUnicode().replace("Pretendard", "BinzipSans")
                record.string = name.encode(record.getEncoding())
    font.flavor = "woff2"
    file = assets / (output + ".woff2")
    font.save(file)
    cmap = TTFont(file).getBestCmap()
    missing = sorted(c for c in chars - cmap.keys() if 0xAC00 <= c < 0xD7A4)
    if missing:
        raise ValueError(f"{file.name} missing {''.join(map(chr,missing))}")
    print(file.name, len(cmap), "glyphs", file.stat().st_size, "bytes")
