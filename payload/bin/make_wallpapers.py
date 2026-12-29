"""Generate neon cyberpunk / synthwave wallpapers for CYBERDECK."""

from __future__ import annotations

import math
import random
from dataclasses import dataclass
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

W, H = 3024, 1964
OUT = Path.home() / ".cyberdeck" / "wallpapers"
FONT = Path.home() / "Library" / "Fonts" / "JetBrainsMonoNerdFontMono-Bold.ttf"


@dataclass(frozen=True)
class Theme:
    name: str
    sky_top: tuple[int, int, int]
    sky_bottom: tuple[int, int, int]
    sun_top: tuple[int, int, int]
    sun_bottom: tuple[int, int, int]
    grid: tuple[int, int, int]
    accent: tuple[int, int, int]
    window_colors: tuple[tuple[int, int, int], ...]


THEMES = (
    Theme("neon_tokyo", (8, 0, 28), (90, 0, 110), (255, 230, 60), (255, 0, 140),
          (255, 0, 200), (0, 255, 255), ((0, 255, 255), (255, 0, 200), (255, 220, 80))),
    Theme("acid_matrix", (0, 8, 4), (0, 60, 40), (180, 255, 60), (0, 200, 120),
          (0, 255, 140), (255, 0, 160), ((0, 255, 140), (180, 255, 60), (0, 200, 255))),
    Theme("blade_dusk", (2, 2, 20), (20, 30, 120), (255, 140, 0), (255, 0, 80),
          (0, 200, 255), (255, 90, 0), ((255, 140, 0), (0, 200, 255), (255, 0, 120))),
)


def lerp(a: tuple[int, int, int], b: tuple[int, int, int], t: float) -> tuple[int, int, int]:
    return tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))  # type: ignore[return-value]


def vertical_gradient(img: Image.Image, top: tuple, bottom: tuple, y0: int, y1: int) -> None:
    draw = ImageDraw.Draw(img)
    for y in range(y0, y1):
        draw.line([(0, y), (W, y)], fill=lerp(top, bottom, (y - y0) / max(1, y1 - y0)))


def glow(layer: Image.Image, radii: tuple[int, ...] = (6, 18, 40)) -> Image.Image:
    """Composite several blurred copies to fake a neon bloom."""
    out = Image.new("RGBA", layer.size, (0, 0, 0, 0))
    for r in radii:
        out = Image.alpha_composite(out, layer.filter(ImageFilter.GaussianBlur(r)))
    return Image.alpha_composite(out, layer)


def make(theme: Theme, seed: int) -> Image.Image:
    rng = random.Random(seed)
    horizon = int(H * 0.62)
    base = Image.new("RGBA", (W, H), (0, 0, 0, 255))
    vertical_gradient(base, theme.sky_top, theme.sky_bottom, 0, horizon)
    vertical_gradient(base, (4, 0, 12), (0, 0, 0), horizon, H)

    # Stars
    d = ImageDraw.Draw(base)
    for _ in range(900):
        x, y = rng.randrange(W), rng.randrange(int(horizon * 0.8))
        b = rng.randint(80, 255)
        s = rng.choice((1, 1, 1, 2, 3))
        d.ellipse([x, y, x + s, y + s], fill=(b, b, b, 255))

    # Striped synthwave sun
    sun = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    sd = ImageDraw.Draw(sun)
    cx, cy, r = W // 2, horizon - 120, 520
    for y in range(cy - r, cy + r):
        half = int(math.sqrt(max(0, r * r - (y - cy) ** 2)))
        t = (y - (cy - r)) / (2 * r)
        # horizontal cut-out bands that thicken toward the bottom
        band = (y - cy) / r
        if band > -0.55 and int((y - cy + r) / (22 - band * 6)) % 3 == 0:
            continue
        sd.line([(cx - half, y), (cx + half, y)], fill=(*lerp(theme.sun_top, theme.sun_bottom, t), 255))
    base = Image.alpha_composite(base, glow(sun, (30, 90)))

    # City skyline silhouette with lit windows
    city = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    cd = ImageDraw.Draw(city)
    lights = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    ld = ImageDraw.Draw(lights)
    x = 0
    while x < W:
        bw = rng.randint(70, 220)
        bh = rng.randint(120, 620) if abs(x - cx) > 600 else rng.randint(60, 260)
        top = horizon - bh
        cd.rectangle([x, top, x + bw, horizon], fill=(6, 2, 16, 255))
        if rng.random() < 0.25:  # antenna
            ax = x + bw // 2
            cd.line([(ax, top), (ax, top - rng.randint(40, 140))], fill=(6, 2, 16, 255), width=6)
            ld.ellipse([ax - 6, top - 150, ax + 6, top - 138], fill=(*theme.accent, 255))
        for wy in range(top + 18, horizon - 14, 26):
            for wx in range(x + 12, x + bw - 14, 22):
                if rng.random() < 0.28:
                    ld.rectangle([wx, wy, wx + 9, wy + 12], fill=(*rng.choice(theme.window_colors), 230))
        if rng.random() < 0.18:  # neon sign strip
            sy = top + rng.randint(20, max(21, bh // 2))
            ld.rectangle([x + 8, sy, x + bw - 8, sy + 10], fill=(*theme.accent, 255))
        x += bw + rng.randint(-10, 14)
    base = Image.alpha_composite(base, city)
    base = Image.alpha_composite(base, glow(lights, (4, 14)))

    # Perspective neon grid floor
    grid = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    gd = ImageDraw.Draw(grid)
    vx = W // 2
    for i in range(-40, 41):
        gd.line([(vx, horizon), (vx + i * 180, H)], fill=(*theme.grid, 255), width=4)
    for k in range(1, 30):
        y = horizon + int((H - horizon) * (k / 30) ** 2.2)
        gd.line([(0, y), (W, y)], fill=(*theme.grid, 255), width=max(2, k // 5))
    gd.line([(0, horizon), (W, horizon)], fill=(*theme.grid, 255), width=6)
    base = Image.alpha_composite(base, glow(grid, (5, 20, 50)))

    # HUD text + glitch title
    hud = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    hd = ImageDraw.Draw(hud)
    try:
        big = ImageFont.truetype(str(FONT), 150)
        small = ImageFont.truetype(str(FONT), 30)
    except OSError:
        big = small = ImageFont.load_default()
    title = "C Y B E R D E C K"
    tw = hd.textlength(title, font=big)
    tx, ty = (W - tw) / 2, 200
    hd.text((tx - 8, ty), title, font=big, fill=(255, 0, 90, 170))
    hd.text((tx + 8, ty), title, font=big, fill=(0, 255, 255, 170))
    hd.text((tx, ty), title, font=big, fill=(255, 255, 255, 255))
    lines = [
        "> SYS.LINK ............ ESTABLISHED",
        "> NEURAL.IF ........... ONLINE",
        "> ICE.LAYER ........... ARMED",
        f"> NODE ID ............. 0x{rng.getrandbits(32):08X}",
    ]
    for i, ln in enumerate(lines):
        hd.text((90, 110 + i * 46), ln, font=small, fill=(*theme.accent, 220))
    hd.text((W - 640, H - 90), f"// {theme.name.upper()} :: BUILD {seed:04d}", font=small,
            fill=(*theme.accent, 200))
    # corner brackets
    for (bx, by, sx, sy) in ((50, 50, 1, 1), (W - 50, 50, -1, 1), (50, H - 50, 1, -1), (W - 50, H - 50, -1, -1)):
        hd.line([(bx, by), (bx + 140 * sx, by)], fill=(*theme.accent, 255), width=5)
        hd.line([(bx, by), (bx, by + 140 * sy)], fill=(*theme.accent, 255), width=5)
    base = Image.alpha_composite(base, glow(hud, (4, 16)))

    # Glitch slices
    for _ in range(14):
        y = rng.randrange(420, horizon - 40)
        hgt = rng.randint(4, 30)
        shift = rng.randint(-60, 60)
        strip = base.crop((0, y, W, y + hgt))
        base.paste(strip, (shift, y))

    # Scanlines
    scan = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    sd2 = ImageDraw.Draw(scan)
    for y in range(0, H, 4):
        sd2.line([(0, y), (W, y)], fill=(0, 0, 0, 55))
    base = Image.alpha_composite(base, scan)
    return base.convert("RGB")


def main() -> None:
    OUT.mkdir(parents=True, exist_ok=True)
    for i, theme in enumerate(THEMES):
        path = OUT / f"{theme.name}.png"
        make(theme, seed=1337 + i * 7).save(path, optimize=True)
        print(path)


if __name__ == "__main__":
    main()
