#!/usr/bin/env python3
"""Render the app icon (1024x1024 PNG) with no external assets.

The icon is drawn, not painted: a dark rounded field, a D-pad ring and an accent OK dot.
Keeping it as code means the icon can be regenerated at any size when the blunt single-size
asset stops being enough.
"""

from __future__ import annotations

import pathlib
import sys

from PIL import Image, ImageDraw

SIZE = 1024
OUT = pathlib.Path(__file__).resolve().parent.parent / "TVRemote/Assets.xcassets/AppIcon.appiconset/icon-1024.png"

DEEP = (12, 14, 20)
MID = (26, 31, 44)
ACCENT = (108, 142, 255)
WHITE = (238, 240, 248)


def rounded(draw: ImageDraw.ImageDraw, box, radius: int, fill) -> None:
    draw.rounded_rectangle(box, radius=radius, fill=fill)


def main() -> int:
    # App icons are masked by iOS, so the artwork fills the whole square.
    image = Image.new("RGB", (SIZE, SIZE), DEEP)
    draw = ImageDraw.Draw(image)

    # Vertical gradient: mid at the top, deep at the bottom.
    for y in range(SIZE):
        t = y / (SIZE - 1)
        draw.line(
            [(0, y), (SIZE, y)],
            fill=tuple(round(MID[i] + (DEEP[i] - MID[i]) * t) for i in range(3)),
        )

    # Everything below is translucent, so it goes on its own layer and is composited once:
    # ImageDraw on an RGB image silently drops the alpha channel.
    layer = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    pen = ImageDraw.Draw(layer)

    cx, cy = SIZE // 2, SIZE // 2

    # The plate the D-pad sits on.
    pen.ellipse((cx - 300, cy - 300, cx + 300, cy + 300), fill=(255, 255, 255, 18),
                outline=(255, 255, 255, 34), width=5)

    # Four arrows, drawn as rounded bars.
    arm, thick, offset = 150, 92, 168
    for dx, dy in ((0, -1), (0, 1), (-1, 0), (1, 0)):
        w = thick if dy else arm
        h = arm if dy else thick
        x0 = cx + dx * offset - w // 2
        y0 = cy + dy * offset - h // 2
        rounded(pen, (x0, y0, x0 + w, y0 + h), thick // 2, (*WHITE, 214))

    # OK.
    dot = 138
    pen.ellipse((cx - dot, cy - dot, cx + dot, cy + dot), fill=(*ACCENT, 255))
    pen.ellipse((cx - dot // 2, cy - dot // 2, cx + dot // 2, cy + dot // 2),
                outline=(255, 255, 255, 235), width=12)

    image = Image.alpha_composite(image.convert("RGBA"), layer).convert("RGB")

    OUT.parent.mkdir(parents=True, exist_ok=True)
    image.save(OUT, format="PNG", optimize=True)
    print(f"wrote {OUT} ({OUT.stat().st_size // 1024} KB)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
