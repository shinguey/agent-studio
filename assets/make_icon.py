"""Draws the Agent Studio icon: assets/agent_studio.ico (16..256 px), a PNG
preview, and assets/tray32.rgba (the tray icon's pixels, embedded in the exe).

A violet tile (the accent of the UI, #7C5CFF) with a white chat bubble that
holds a four-point sparkle (the agent). At 24 px and below, a simpler drawing:
the bubble's tail and the green status dot go, the sparkle grows.

    python -I assets/make_icon.py
"""
import math
import os
import sys

from PIL import Image, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
SIZES = [16, 20, 24, 32, 40, 48, 64, 96, 128, 256]


def lerp(a, b, t):
    return tuple(round(a[i] + (b[i] - a[i]) * t) for i in range(len(a)))


def sparkle(cx, cy, r, waist):
    """A four-point star: tips at r, the waist (between tips) at r*waist."""
    pts = []
    for k in range(16):
        ang = math.pi / 2 + k * math.pi / 8
        if k % 4 == 0:
            rad = r
        elif k % 2 == 0:
            rad = r * waist
        else:
            rad = r * waist * 1.08
        pts.append((cx + rad * math.cos(ang), cy - rad * math.sin(ang)))
    return pts


def draw(size, simple=None):
    S = max(size * 8, 1024)  # drawn big, scaled down: smooth edges
    u = S / 256.0  # a unit of the 256 px design
    small = size <= 24 if simple is None else simple

    # the tile: a rounded square with a diagonal gradient
    grad = Image.new("RGBA", (S, S))
    gp = grad.load()
    top, bottom = (0x9A, 0x7F, 0xFF), (0x52, 0x30, 0xE0)
    for y in range(S):
        for x in range(0, S, 4):
            t = (x * 0.35 + y * 0.65) / S
            c = lerp(top, bottom, t) + (255,)
            for dx in range(4):
                if x + dx < S:
                    gp[x + dx, y] = c
    pad = (8 if not small else 4) * u
    mask = Image.new("L", (S, S), 0)
    ImageDraw.Draw(mask).rounded_rectangle([pad, pad, S - pad, S - pad], radius=(56 if not small else 48) * u, fill=255)
    img = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    img.paste(grad, (0, 0), mask)
    d = ImageDraw.Draw(img)

    # a soft light on the top of the tile
    if not small:
        hl = Image.new("L", (S, S), 0)
        ImageDraw.Draw(hl).rounded_rectangle([pad, pad, S - pad, S * 0.5], radius=56 * u, fill=28)
        img.paste(Image.new("RGBA", (S, S), (255, 255, 255, 255)), (0, 0), Image.composite(hl, Image.new("L", (S, S), 0), mask))

    # the chat bubble
    white = (255, 255, 255, 255)
    if small:
        box = [44 * u, 50 * u, 212 * u, 190 * u]
        d.rounded_rectangle(box, radius=44 * u, fill=white)
        d.polygon([(66 * u, 170 * u), (60 * u, 222 * u), (110 * u, 184 * u)], fill=white)
        cx, cy, r = 128 * u, 120 * u, 56 * u
    else:
        box = [48 * u, 56 * u, 208 * u, 184 * u]
        d.rounded_rectangle(box, radius=40 * u, fill=white)
        # the tail, bottom left
        d.polygon([(74 * u, 172 * u), (66 * u, 214 * u), (114 * u, 180 * u)], fill=white)
        cx, cy, r = 128 * u, 120 * u, 46 * u

    # the sparkle, in the accent
    accent = (0x6A, 0x48, 0xF5, 255)
    d.polygon(sparkle(cx, cy, r, 0.30), fill=accent)
    if not small:
        # a little one beside it
        d.polygon(sparkle(cx + 50 * u, cy + 30 * u, 15 * u, 0.32), fill=accent)
        # the status dot: an agent at work (the green of the UI)
        g = 200 * u, 60 * u
        d.ellipse([g[0] - 26 * u, g[1] - 26 * u, g[0] + 26 * u, g[1] + 26 * u], fill=(0x52, 0x30, 0xE0, 255))
        d.ellipse([g[0] - 18 * u, g[1] - 18 * u, g[0] + 18 * u, g[1] + 18 * u], fill=(0x3D, 0xD6, 0x8C, 255))

    return img.resize((size, size), Image.LANCZOS)


def main():
    out_dir = HERE
    images = {s: draw(s) for s in SIZES}
    ico = os.path.join(out_dir, "agent_studio.ico")
    images[256].save(ico, format="ICO", sizes=[(s, s) for s in SIZES], append_images=[images[s] for s in SIZES if s != 256])
    images[256].save(os.path.join(out_dir, "agent_studio.png"))
    # the tray icon: raw RGBA, 32x32, the simple drawing (shown at 16 px)
    with open(os.path.join(out_dir, "tray32.rgba"), "wb") as f:
        f.write(draw(32, simple=True).tobytes())
    # a preview of every size side by side, on dark and light
    w = sum(SIZES) + 12 * (len(SIZES) + 1)
    sheet = Image.new("RGBA", (w, 2 * 256 + 36), (0x1A, 0x1B, 0x20, 255))
    ImageDraw.Draw(sheet).rectangle([0, 256 + 24, w, 2 * 256 + 36], fill=(0xF2, 0xF3, 0xF5, 255))
    x = 12
    for s in SIZES:
        sheet.alpha_composite(images[s], (x, 256 - s + 12))
        sheet.alpha_composite(images[s], (x, 256 + 24 + 256 - s))
        x += s + 12
    preview = sys.argv[1] if len(sys.argv) > 1 else os.path.join(out_dir, "icon_preview.png")
    sheet.save(preview)
    print(ico, preview)


if __name__ == "__main__":
    main()
