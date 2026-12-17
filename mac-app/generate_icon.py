#!/usr/bin/env python3
"""Generate macOS .iconset and full-bleed opaque iOS/watchOS 1024x1024 PNG icons for Echooooo."""

import argparse
import math
import os
from PIL import Image, ImageDraw, ImageFilter


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def lerp_color(c1: tuple[int, int, int], c2: tuple[int, int, int], t: float) -> tuple[int, int, int]:
    return (
        int(lerp(c1[0], c2[0], t)),
        int(lerp(c1[1], c2[1], t)),
        int(lerp(c1[2], c2[2], t)),
    )


def _draw_acoustic_bean_emblem(canvas: Image.Image, scale: int, emblem_scale: float = 1.0) -> Image.Image:
    """Composite the ambient aura, tilted Acoustic Bean silhouette, and 5 waveform bars."""
    s = canvas.width
    cx, cy = s * 0.5, s * 0.5
    es = scale * emblem_scale

    # Ambient cyan aura behind the bean
    aura = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    a_draw = ImageDraw.Draw(aura)
    a_r = int(260 * es)
    a_draw.ellipse([cx - a_r, cy - a_r, cx + a_r, cy + a_r], fill=(56, 232, 210, 52))
    aura = aura.filter(ImageFilter.GaussianBlur(radius=48 * es))
    canvas = Image.alpha_composite(canvas, aura)

    # Organic acoustic bean polygon (parametric superellipse with gentle kidney curve)
    pts = []
    rx = 228 * es
    ry = 278 * es
    angle = -0.24  # gentle tilt
    cos_a, sin_a = math.cos(angle), math.sin(angle)
    steps = 180
    for i in range(steps):
        theta = 2.0 * math.pi * i / steps
        bx = rx * math.cos(theta)
        by = ry * math.sin(theta)
        indent = 0.24 * rx * math.cos(theta) * (math.sin(theta) ** 2)
        if math.cos(theta) > 0:
            bx -= indent * 1.45
        else:
            bx -= indent * 0.45
        px_rot = cx + bx * cos_a - by * sin_a
        py_rot = cy + bx * sin_a + by * cos_a
        pts.append((px_rot, py_rot))

    # Bean shadow
    bean_shadow = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    bs_draw = ImageDraw.Draw(bean_shadow)
    bs_pts = [(x, y + 14 * es) for (x, y) in pts]
    bs_draw.polygon(bs_pts, fill=(4, 14, 28, 95))
    bean_shadow = bean_shadow.filter(ImageFilter.GaussianBlur(radius=16 * es))
    canvas = Image.alpha_composite(canvas, bean_shadow)

    # Bean gradient fill (frosted pearl -> soft mint-cyan)
    bean_layer = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    bean_grad = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    bg_px = bean_grad.load()
    y_min = max(0, int(cy - ry * 1.2))
    y_max = min(s, int(cy + ry * 1.2))
    x_min = max(0, int(cx - rx * 1.2))
    x_max = min(s, int(cx + rx * 1.2))
    for y in range(y_min, y_max):
        t = max(0.0, min(1.0, (y - (cy - ry)) / (2 * ry)))
        col = lerp_color((248, 252, 255), (186, 245, 240), t)
        for x in range(x_min, x_max):
            bg_px[x, y] = (*col, 248)

    bean_mask = Image.new("L", (s, s), 0)
    bm_draw = ImageDraw.Draw(bean_mask)
    bm_draw.polygon(pts, fill=255)
    bean_layer.paste(bean_grad, (0, 0), bean_mask)
    canvas = Image.alpha_composite(canvas, bean_layer)

    # Five sleek acoustic waveform bars inside the bean
    wave_layer = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    w_draw = ImageDraw.Draw(wave_layer)
    bar_heights = [96, 178, 254, 166, 92]
    bar_w = 28 * es
    gap = 22 * es
    total_w = len(bar_heights) * bar_w + (len(bar_heights) - 1) * gap
    start_x = cx - total_w / 2.0

    for idx, h in enumerate(bar_heights):
        bh = h * es
        x0 = start_x + idx * (bar_w + gap)
        y0 = cy - bh / 2.0
        x1 = x0 + bar_w
        y1 = cy + bh / 2.0
        bar_color = (16, 46, 86, 235) if idx % 2 == 0 else (15, 118, 110, 238)
        w_draw.rounded_rectangle([x0, y0, x1, y1], radius=bar_w / 2.0, fill=bar_color)

    return Image.alpha_composite(canvas, wave_layer)


def _create_gradient_backdrop(s: int) -> Image.Image:
    """Create the full-bleed deep indigo -> ocean -> acoustic teal gradient backdrop."""
    grad = Image.new("RGBA", (s, s), (0, 0, 0, 255))
    px = grad.load()
    c_top = (19, 25, 62)       # Deep indigo
    c_mid = (22, 54, 96)       # Midnight slate blue
    c_bot = (13, 122, 114)     # Rich acoustic teal

    for y in range(s):
        ty = y / (s - 1)
        for x in range(s):
            tx = x / (s - 1)
            t = 0.58 * ty + 0.42 * tx
            if t < 0.5:
                r, g, b = lerp_color(c_top, c_mid, t * 2.0)
            else:
                r, g, b = lerp_color(c_mid, c_bot, (t - 0.5) * 2.0)

            # Soft radial luminous glow near upper-center
            dx = (x - s * 0.42) / (s * 0.55)
            dy = (y - s * 0.34) / (s * 0.55)
            dist2 = dx * dx + dy * dy
            glow = max(0.0, 1.0 - dist2) ** 2.2
            r = min(255, int(r + 32 * glow))
            g = min(255, int(g + 56 * glow))
            b = min(255, int(b + 72 * glow))
            px[x, y] = (r, g, b, 255)
    return grad


def create_master_icon(size: int = 1024) -> Image.Image:
    # Work at 2x resolution for crisp anti-aliased vector-like edges
    scale = 2
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # macOS Big Sur+ icon grid: ~100px padding on 1024 canvas
    pad = int(100 * scale)
    box_size = s - 2 * pad
    radius = int(box_size * 0.225)

    # 1. Soft drop shadow beneath squircle
    shadow_layer = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    s_draw = ImageDraw.Draw(shadow_layer)
    s_draw.rounded_rectangle(
        [pad, pad + int(18 * scale), s - pad, s - pad + int(18 * scale)],
        radius=radius,
        fill=(6, 12, 28, 110),
    )
    shadow_layer = shadow_layer.filter(ImageFilter.GaussianBlur(radius=22 * scale))
    canvas = Image.alpha_composite(canvas, shadow_layer)

    # 2. Diagonal deep indigo -> ocean -> teal gradient background
    grad = _create_gradient_backdrop(s)

    mask = Image.new("L", (s, s), 0)
    m_draw = ImageDraw.Draw(mask)
    m_draw.rounded_rectangle([pad, pad, s - pad, s - pad], radius=radius, fill=255)

    tile = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    tile.paste(grad, (0, 0), mask)
    canvas = Image.alpha_composite(canvas, tile)

    # 3. Subtle specular inner rim
    rim = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    rim_draw = ImageDraw.Draw(rim)
    rim_draw.rounded_rectangle(
        [pad + 2, pad + 2, s - pad - 2, s - pad - 2],
        radius=radius - 2,
        outline=(255, 255, 255, 48),
        width=int(2.5 * scale),
    )
    canvas = Image.alpha_composite(canvas, rim)

    # 4. Acoustic Bean emblem + waveform bars
    canvas = _draw_acoustic_bean_emblem(canvas, scale=scale, emblem_scale=1.0)

    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def create_ios_icon(size: int = 1024) -> Image.Image:
    """Create a full-bleed opaque RGB 1024x1024 icon compliant with App Store ITMS-90022/90704."""
    scale = 2
    s = size * scale
    canvas = _create_gradient_backdrop(s)
    # 1.10x emblem fills iOS squircle harmoniously while staying well inside watchOS circular safe zone
    canvas = _draw_acoustic_bean_emblem(canvas, scale=scale, emblem_scale=1.10)
    return canvas.resize((size, size), Image.Resampling.LANCZOS).convert("RGB")


def export_ios_icon(output_path: str, size: int = 1024) -> None:
    parent = os.path.dirname(os.path.abspath(output_path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    icon = create_ios_icon(size)
    assert icon.mode == "RGB", f"Expected RGB mode for iOS icon, got {icon.mode}"
    assert icon.size == (size, size), f"Expected {(size, size)}, got {icon.size}"
    icon.save(output_path, format="PNG", optimize=True)


def export_iconset(iconset_dir: str) -> None:
    os.makedirs(iconset_dir, exist_ok=True)
    master = create_master_icon(1024)
    specs = [
        ("icon_16x16.png", 16),
        ("icon_16x16@2x.png", 32),
        ("icon_32x32.png", 32),
        ("icon_32x32@2x.png", 64),
        ("icon_128x128.png", 128),
        ("icon_128x128@2x.png", 256),
        ("icon_256x256.png", 256),
        ("icon_256x256@2x.png", 512),
        ("icon_512x512.png", 512),
        ("icon_512x512@2x.png", 1024),
    ]
    for filename, px in specs:
        out_path = os.path.join(iconset_dir, filename)
        if px == 1024:
            master.save(out_path, format="PNG")
        else:
            master.resize((px, px), Image.Resampling.LANCZOS).save(out_path, format="PNG")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Generate Echooooo macOS .iconset or iOS/watchOS 1024px icon.")
    parser.add_argument(
        "iconset_dir",
        nargs="?",
        default=None,
        help="Output directory for macOS .iconset (default: AppIcon.iconset when --ios-icon is omitted).",
    )
    parser.add_argument(
        "--ios-icon",
        action="append",
        dest="ios_icons",
        metavar="OUTPUT_PNG",
        help="Generate full-bleed opaque 1024x1024 RGB PNG for iOS/watchOS AppIcon.appiconset.",
    )
    args = parser.parse_args()

    if args.ios_icons:
        for out_png in args.ios_icons:
            export_ios_icon(out_png)
            print(f"Generated full-bleed opaque 1024x1024 RGB icon at {out_png}")

    if args.iconset_dir or not args.ios_icons:
        target = args.iconset_dir or "AppIcon.iconset"
        export_iconset(target)
        print(f"Generated iconset at {target}")
