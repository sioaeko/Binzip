#!/usr/bin/env python3
"""Render the checked-in Binzip SVGs with Python + Pillow only.

Supports our deliberately small SVG subset: absolute M/L/H/V/C/Q/Z paths,
rect/rx, circle, ellipse, groups, fill opacity, both fill rules and two-stop
objectBoundingBox linear gradients. No browser, fonts or external SVG renderer
is used for icon geometry. See README.md for the size-responsive zipper detail.
"""
from __future__ import annotations

import argparse
from functools import lru_cache
import hashlib
import json
import math
from pathlib import Path
import re
import xml.etree.ElementTree as ET

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent
PNG_SIZES = (16, 20, 24, 32, 48, 64, 96, 256)
ICO_SIZES = (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
# macOS .icns frames and the Linux hicolor theme sizes (app icon only).
ICNS_SIZES = (16, 32, 64, 128, 256, 512, 1024)
HICOLOR_SIZES = (16, 24, 32, 48, 64, 128, 256, 512)
LINUX_ID = 'io.github.binzip.Binzip'
UI_NAMES = ('open', 'extract', 'new-archive', 'add', 'delete', 'test', 'view',
            'code-page', 'info', 'settings', 'success', 'cancelled', 'warning',
            'modify', 'lock', 'folder-small')
BRAND_NAMES = ('app', 'archive-document')
NAMES = UI_NAMES + BRAND_NAMES
TOKEN = re.compile(r'[MLHVCQZ]|[-+]?(?:\d*\.\d+|\d+\.?\d*)(?:[eE][-+]?\d+)?')
SS = 4


def tag(node):
    return node.tag.rsplit('}', 1)[-1]


def color(value):
    value = value.lstrip('#')
    if len(value) != 6:
        raise ValueError(f'Expected explicit RGB hex color, got {value!r}')
    return tuple(int(value[i:i + 2], 16) for i in (0, 2, 4))


def flatten_path(data, scale):
    """Flatten Bezier curves to <= 0.5 supersample-pixel chord spacing."""
    tokens = TOKEN.findall(data)
    if re.sub(r'[\s,]', '', TOKEN.sub('', data)):
        raise ValueError(f'Unsupported SVG path syntax: {data}')
    contours, points = [], []
    position, start = (0., 0.), (0., 0.)
    index, command = 0, None

    def number():
        nonlocal index
        n = float(tokens[index])
        index += 1
        return n

    while index < len(tokens):
        if tokens[index].isalpha():
            command = tokens[index]
            index += 1
        if command == 'Z':
            if points:
                contours.append(points)
                points = []
            position = start
            command = None
            continue
        if command == 'M':
            if points:
                contours.append(points)
            position = start = (number(), number())
            points = [position]
            command = 'L'
        elif command in ('L', 'H', 'V'):
            position = ((number(), number()) if command == 'L' else
                        (number(), position[1]) if command == 'H' else
                        (position[0], number()))
            points.append(position)
        elif command in ('C', 'Q'):
            p0 = position
            p1 = (number(), number())
            p2 = (number(), number())
            p3 = (number(), number()) if command == 'C' else p2
            control = (p0, p1, p2, p3) if command == 'C' else (p0, p1, p2)
            length = sum(math.dist(a, b) for a, b in zip(control, control[1:]))
            steps = max(8, math.ceil(length * scale * 2))
            for step in range(1, steps + 1):
                t = step / steps
                u = 1 - t
                if command == 'C':
                    point = tuple(u**3*p0[k] + 3*u*u*t*p1[k] +
                                  3*u*t*t*p2[k] + t**3*p3[k] for k in (0, 1))
                else:
                    point = tuple(u*u*p0[k] + 2*u*t*p1[k] + t*t*p2[k] for k in (0, 1))
                points.append(point)
            position = p3
        else:
            raise ValueError(f'Unsupported SVG command: {command}')
    if points:
        contours.append(points)
    return [[(x * scale, y * scale) for x, y in points] for points in contours]


def path_mask(contours, side, rule):
    """Scan-convert using pixel centers and SVG evenodd/nonzero winding."""
    mask = Image.new('L', (side, side))
    draw = ImageDraw.Draw(mask)
    rows = [[] for _ in range(side)]
    for points in contours:
        for (x0, y0), (x1, y1) in zip(points, points[1:] + points[:1]):
            if y0 == y1:
                continue
            direction = 1 if y1 > y0 else -1
            first = max(0, math.ceil(min(y0, y1) - .5))
            last = min(side, math.ceil(max(y0, y1) - .5))
            for y in range(first, last):
                x = x0 + (y + .5 - y0) * (x1 - x0) / (y1 - y0)
                rows[y].append((x, direction))
    for y, events in enumerate(rows):
        winding = 0
        left = None
        for x, direction in sorted(events):
            was_inside = winding % 2 != 0 if rule == 'evenodd' else winding != 0
            winding += direction
            inside = winding % 2 != 0 if rule == 'evenodd' else winding != 0
            if inside and not was_inside:
                left = x
            elif was_inside and not inside and left is not None:
                a, b = max(0, math.ceil(left - .5)), min(side - 1, math.ceil(x - .5) - 1)
                if a <= b:
                    draw.line((a, y, b, y), fill=255)
    return mask


def geometry(node, side, scale, rule):
    kind = tag(node)
    attr = node.attrib
    if kind == 'path':
        contours = flatten_path(attr['d'], scale)
        coordinates = [point for contour in contours for point in contour]
        bounds = (min(x for x, _ in coordinates), min(y for _, y in coordinates),
                  max(x for x, _ in coordinates), max(y for _, y in coordinates))
        return path_mask(contours, side, rule), bounds
    if kind == 'rect':
        x, y, width, height = (float(attr.get(k, 0)) for k in ('x', 'y', 'width', 'height'))
        bounds = tuple(v * scale for v in (x, y, x + width, y + height))
        radius = min(float(attr.get('rx', 0)), width / 2, height / 2) * scale
    elif kind in ('circle', 'ellipse'):
        cx, cy = float(attr['cx']), float(attr['cy'])
        rx = float(attr['r'] if kind == 'circle' else attr['rx'])
        ry = float(attr['r'] if kind == 'circle' else attr['ry'])
        bounds = tuple(v * scale for v in (cx - rx, cy - ry, cx + rx, cy + ry))
    else:
        raise ValueError(f'Unsupported SVG element: {kind}')
    mask = Image.new('L', (side, side))
    draw = ImageDraw.Draw(mask)
    # Pillow includes the last coordinate; subtract half a sample for SVG extents.
    box = tuple(v - .5 for v in bounds)
    if kind == 'rect':
        draw.rounded_rectangle(box, radius=radius, fill=255)
    else:
        draw.ellipse(box, fill=255)
    return mask, bounds


def gradient_layer(node, bounds, side):
    if node.get('gradientUnits', 'objectBoundingBox') != 'objectBoundingBox':
        raise ValueError('Only objectBoundingBox gradients are supported')
    stops = [(float(s.get('offset')), color(s.get('stop-color'))) for s in node]
    if len(stops) != 2 or [s[0] for s in stops] != [0., 1.]:
        raise ValueError('Expected two gradient stops at 0 and 1')
    x1, y1, x2, y2 = (float(node.get(k, default)) for k, default in
                       (('x1', 0), ('y1', 0), ('x2', 1), ('y2', 0)))
    dx, dy = x2 - x1, y2 - y1
    denominator = dx*dx + dy*dy
    left, top, right, bottom = bounds
    width, height = right - left, bottom - top
    lut = [tuple(round(a + (b - a) * i / 1024) for a, b in zip(stops[0][1], stops[1][1]))
           for i in range(1025)]
    pixels = bytearray(side * side * 4)
    # Extend the paint past its geometric bounds. Pillow's inclusive primitive
    # masks can cover a neighboring supersample; unpainted RGB there would turn
    # into a dark fringe when the mask replaces the layer's alpha channel.
    for y in range(max(0, math.floor(top) - 2), min(side, math.ceil(bottom) + 2)):
        ny = ((y + .5 - top) / height - y1) * dy
        for x in range(max(0, math.floor(left) - 2), min(side, math.ceil(right) + 2)):
            t = (((x + .5 - left) / width - x1) * dx + ny) / denominator
            rgb = lut[max(0, min(1024, round(t * 1024)))]
            offset = (y * side + x) * 4
            pixels[offset:offset + 4] = bytes((*rgb, 255))
    return Image.frombytes('RGBA', (side, side), bytes(pixels))


@lru_cache(maxsize=512)
def render(name, size, dark=False):
    svg = ET.parse(ROOT / 'svg' / f'{name}.svg').getroot()
    viewbox = [float(v) for v in svg.get('viewBox').split()]
    if viewbox[:2] != [0., 0.] or viewbox[2] != viewbox[3]:
        raise ValueError('Expected square viewBox at origin')
    side, scale = size * SS, size * SS / viewbox[2]
    result = Image.new('RGBA', (side, side))
    gradients = {node.get('id'): node for node in svg.iter() if tag(node) == 'linearGradient'}
    replacements = {}
    if dark and name in UI_NAMES:
        replacements = {svg.get('data-primary'): svg.get('data-dark-primary'),
                        svg.get('data-secondary'): svg.get('data-dark-secondary')}

    def visit(node, inherited_fill='#000000', inherited_opacity=1., inherited_rule='nonzero'):
        kind = tag(node)
        if kind in ('title', 'defs', 'style'):
            return
        classes = node.get('class', '').split()
        # This is the exact @media rule declared in app/document SVG sources.
        if ('detail' in classes and size <= 24) or ('compact' in classes and size > 24):
            return
        fill = node.get('fill', inherited_fill)
        opacity = float(node.get('fill-opacity', inherited_opacity))
        rule = node.get('fill-rule', inherited_rule)
        if kind in ('svg', 'g'):
            for child in node:
                visit(child, fill, opacity, rule)
            return
        if any(key in node.attrib for key in ('stroke', 'transform', 'filter')):
            raise ValueError('Strokes, transforms and filters are not used by these icons')
        mask, bounds = geometry(node, side, scale, rule)
        if fill.startswith('url(#'):
            layer = gradient_layer(gradients[fill[5:-1]], bounds, side)
        else:
            layer = Image.new('RGBA', (side, side), (*color(replacements.get(fill, fill)), 255))
        if opacity != 1:
            mask = mask.point(lambda alpha: round(alpha * opacity))
        layer.putalpha(mask)
        result.alpha_composite(layer)

    visit(svg)
    return result.resize((size, size), Image.Resampling.LANCZOS)


def mac_icon(name, size):
    """macOS icon grid: the artwork sits in the middle 824/1024 of the canvas with a soft
    drop shadow, the way system app icons do. The document icon keeps its own page shape."""
    if name != 'app':
        return render(name, size)
    body = max(1, round(size * 824 / 1024))
    art = render(name, body)
    canvas = Image.new('RGBA', (size, size))
    offset = (size - body) // 2
    if size >= 32:
        shadow = Image.new('RGBA', (size, size))
        alpha = Image.new('L', (size, size))
        alpha.paste(art.getchannel('A'), (offset, offset + round(size * 10 / 1024)))
        shadow.putalpha(alpha.point(lambda a: a * 77 // 255).filter(ImageFilter.GaussianBlur(size * 10 / 1024)))
        canvas.alpha_composite(shadow)
    canvas.alpha_composite(art, (offset, offset))
    return canvas


def write_platform_icons():
    """Binzip.icns / Archive.icns for macOS and the hicolor PNG set for Linux."""
    (ROOT / 'icns').mkdir(exist_ok=True)
    for name, filename in (('app', 'Binzip.icns'), ('archive-document', 'Archive.icns')):
        frames = [mac_icon(name, size) for size in ICNS_SIZES]
        frames[-1].save(ROOT / 'icns' / filename, format='ICNS', append_images=frames[:-1])
    for size in HICOLOR_SIZES:
        folder = ROOT / 'linux' / 'hicolor' / f'{size}x{size}' / 'apps'
        folder.mkdir(parents=True, exist_ok=True)
        render('app', size).save(folder / f'{LINUX_ID}.png', optimize=True)


def font(size):
    # Labels only; icon artwork never depends on fonts. Pillow bundles fallback.
    for path in (Path('C:/Windows/Fonts/segoeui.ttf'), Path('/System/Library/Fonts/SFNS.ttf'),
                 Path('/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf')):
        if path.exists():
            return ImageFont.truetype(str(path), size)
    return ImageFont.load_default(size=size)


def label(draw, position, text, size, fill):
    draw.text(position, text, font=font(size), fill=fill)


def make_preview():
    # Two quiet, directly comparable panels; no frames around individual icons.
    sheet = Image.new('RGB', (1440, 1040), '#F3F3F3')
    draw = ImageDraw.Draw(sheet)
    for panel, dark in enumerate((False, True)):
        origin = panel * 720
        background, ink, muted, rule = (('#202020', '#F5F5F5', '#B8B8BE', '#3A3A3E') if dark else
                                        ('#F3F3F3', '#232329', '#66666E', '#DCDCE1'))
        draw.rectangle((origin, 0, origin + 719, 1039), fill=background)
        label(draw, (origin + 40, 28), 'BINZIP  /  ICON STUDY', 14, muted)
        label(draw, (origin + 40, 59), 'Dark' if dark else 'Light', 32, ink)
        label(draw, (origin + 40, 107), '18 icons   /   filled two-tone   /   48 px', 15, muted)
        draw.line((origin + 40, 146, origin + 680, 146), fill=rule)
        for i, name in enumerate(UI_NAMES):
            x = origin + 40 + (i % 4) * 162
            y = 173 + (i // 4) * 112
            sheet.paste(render(name, 48, dark), (x + 51, y), render(name, 48, dark))
            text_width = draw.textlength(name, font=font(15))
            label(draw, (x + (150 - text_width) / 2, y + 60), name, 15, ink)
        draw.line((origin + 40, 628, origin + 680, 628), fill=rule)
        for i, name in enumerate(BRAND_NAMES):
            x, y = origin + 40 + i * 324, 652
            icon = render(name, 48)
            sheet.paste(icon, (x, y), icon)
            label(draw, (x + 64, y + 12), name, 17, ink)
        label(draw, (origin + 40, 738), 'Actual-size check  /  16 · 20 · 24 · 32 px', 16, muted)
        for row, name in enumerate(('open', 'extract', 'test', 'settings', 'app', 'archive-document')):
            x = origin + 40 + (row % 3) * 216
            y = 785 + (row // 3) * 96
            for i, size in enumerate((16, 20, 24, 32)):
                icon = render(name, size, dark)
                sheet.paste(icon, (x + i * 43, y + (32 - size) // 2), icon)
            label(draw, (x, y + 42), name, 13, muted)
        draw.line((origin + 40, 984, origin + 680, 984), fill=rule)
        label(draw, (origin + 40, 1000), 'SVG sources  •  Pillow 4× rendering  •  No app changes', 13, muted)
    sheet.save(ROOT / 'preview.png')
    # Dedicated 1:1 small-size inspection across every asset.
    sheet = Image.new('RGB', (1320, 1190), '#F3F3F3')
    draw = ImageDraw.Draw(sheet)
    for panel, dark in enumerate((False, True)):
        origin = panel * 660
        bg, ink, muted = ('#202020', '#F5F5F5', '#B8B8BE') if dark else ('#F3F3F3', '#232329', '#66666E')
        draw.rectangle((origin, 0, origin + 659, 1189), fill=bg)
        label(draw, (origin + 28, 24), 'Dark / actual pixels' if dark else 'Light / actual pixels', 22, ink)
        for col, size in enumerate((16, 20, 24, 32, 48, 64)):
            label(draw, (origin + 224 + col * 68, 67), str(size), 13, muted)
        for row, name in enumerate(NAMES):
            y = 100 + row * 59
            label(draw, (origin + 28, y + 17), name, 15, ink)
            for col, size in enumerate((16, 20, 24, 32, 48, 64)):
                icon = render(name, size, dark)
                sheet.paste(icon, (origin + 208 + col * 68 + (64-size)//2, y + (54-size)//2), icon)
    sheet.save(ROOT / 'preview-sizes.png')


def verify_outputs():
    outputs = []
    for name in NAMES:
        svg = ET.parse(ROOT / 'svg' / f'{name}.svg').getroot()
        forbidden = {'text', 'image', 'use', 'script', 'foreignObject'}
        assert not any(tag(node) in forbidden for node in svg.iter()), name
        for node in svg.iter():
            assert not any(key.endswith('href') for key in node.attrib), name
        for dark in ((False, True) if name in UI_NAMES else (False,)):
            for size in PNG_SIZES:
                file = ROOT / 'png' / f'{name}{"-dark" if dark else ""}-{size}.png'
                with Image.open(file) as image:
                    assert image.mode == 'RGBA' and image.size == (size, size), file
                    alpha = image.getchannel('A')
                    assert alpha.getextrema() == (0, 255) and alpha.getbbox(), file
                    assert image.tobytes() == render(name, size, dark).tobytes(), file
                outputs.append(file)
    for name, filename in (('app', 'Binzip.ico'), ('archive-document', 'Archive.ico')):
        file = ROOT / 'ico' / filename
        with Image.open(file) as image:
            assert image.ico.sizes() == {(n, n) for n in ICO_SIZES}, file
            for size in ICO_SIZES:
                assert image.ico.getimage((size, size)).tobytes() == render(name, size).tobytes(), (file, size)
        outputs.append(file)
    for filename in ('Binzip.icns', 'Archive.icns'):
        file = ROOT / 'icns' / filename
        with Image.open(file) as image:
            assert image.size == (1024, 1024), file
        outputs.append(file)
    for size in HICOLOR_SIZES:
        file = ROOT / 'linux' / 'hicolor' / f'{size}x{size}' / 'apps' / f'{LINUX_ID}.png'
        with Image.open(file) as image:
            assert image.tobytes() == render('app', size).tobytes(), file
        outputs.append(file)
    for filename in ('preview.png', 'preview-sizes.png'):
        file = ROOT / filename
        with Image.open(file) as image:
            image.verify()
        outputs.append(file)
    manifest = {
        'svg_count': len(NAMES), 'png_count': 272, 'ico_count': 2,
        'ico_sizes': ICO_SIZES, 'supersampling': SS,
        'verification': 'All PNG pixels match SVG renderer; all 20 ICO frames match their size-specific render.',
        'files': [{'path': file.relative_to(ROOT).as_posix(), 'sha256': hashlib.sha256(file.read_bytes()).hexdigest()}
                  for file in sorted(outputs)]
    }
    (ROOT / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n', encoding='utf-8')
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-only', action='store_true', help='Check existing exports without rewriting images')
    args = parser.parse_args()
    if not args.verify_only:
        (ROOT / 'png').mkdir(exist_ok=True)
        (ROOT / 'ico').mkdir(exist_ok=True)
        for name in NAMES:
            for dark in ((False, True) if name in UI_NAMES else (False,)):
                for size in PNG_SIZES:
                    file = ROOT / 'png' / f'{name}{"-dark" if dark else ""}-{size}.png'
                    render(name, size, dark).save(file, optimize=True)
        for name, filename in (('app', 'Binzip.ico'), ('archive-document', 'Archive.ico')):
            frames = [render(name, size) for size in ICO_SIZES]
            frames[-1].save(ROOT / 'ico' / filename, format='ICO',
                            sizes=[(size, size) for size in ICO_SIZES], append_images=frames[:-1])
        write_platform_icons()
        make_preview()
    result = verify_outputs()
    print(f"Verified {result['svg_count']} SVG sources, {result['png_count']} PNGs, "
          f"{result['ico_count']} ICOs (10 exact frames each), and 2 previews.")
    print(ROOT / 'preview.png')


if __name__ == '__main__':
    main()
