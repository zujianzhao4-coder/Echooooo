#!/usr/bin/env python3
"""Generate crisp, Retina-ready transparent RGBA studio assets for Echooooo Mac & iOS UI."""

from __future__ import annotations

import math
import os
from pathlib import Path
from PIL import Image, ImageDraw, ImageFilter

REPO_ROOT = Path(__file__).resolve().parent.parent
OUT_DIR = REPO_ROOT / "mac-app" / "EchoBeanMac" / "Sources" / "EchoBeanMac" / "Resources" / "Assets"


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def lerp_rgba(
    c1: tuple[int, int, int, int],
    c2: tuple[int, int, int, int],
    t: float,
) -> tuple[int, int, int, int]:
    t = max(0.0, min(1.0, t))
    return tuple(int(lerp(c1[i], c2[i], t)) for i in range(4))  # type: ignore[return-value]


def make_gradient_rect(
    size: tuple[int, int],
    top_color: tuple[int, int, int, int],
    bottom_color: tuple[int, int, int, int],
    diagonal: bool = True,
) -> Image.Image:
    w, h = size
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    px = img.load()
    for y in range(h):
        ty = y / max(h - 1, 1)
        for x in range(w):
            tx = x / max(w - 1, 1)
            t = 0.62 * ty + 0.38 * tx if diagonal else ty
            px[x, y] = lerp_rgba(top_color, bottom_color, t)
    return img


def draw_rounded_gradient(
    canvas: Image.Image,
    box: tuple[float, float, float, float],
    radius: float,
    top_color: tuple[int, int, int, int],
    bottom_color: tuple[int, int, int, int],
    outline: tuple[int, int, int, int] | None = None,
    outline_width: int = 2,
    shadow_alpha: int = 65,
    shadow_offset_y: float = 10,
    shadow_blur: float = 18,
) -> Image.Image:
    w, h = canvas.size
    x0, y0, x1, y1 = box
    if shadow_alpha > 0:
        sh = Image.new("RGBA", (w, h), (0, 0, 0, 0))
        sd = ImageDraw.Draw(sh)
        sd.rounded_rectangle(
            [x0, y0 + shadow_offset_y, x1, y1 + shadow_offset_y],
            radius=radius,
            fill=(10, 18, 32, shadow_alpha),
        )
        sh = sh.filter(ImageFilter.GaussianBlur(radius=shadow_blur))
        canvas = Image.alpha_composite(canvas, sh)

    grad = make_gradient_rect((w, h), top_color, bottom_color)
    mask = Image.new("L", (w, h), 0)
    md = ImageDraw.Draw(mask)
    md.rounded_rectangle([x0, y0, x1, y1], radius=radius, fill=255)
    layer = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    layer.paste(grad, (0, 0), mask)
    canvas = Image.alpha_composite(canvas, layer)

    if outline is not None:
        ol = Image.new("RGBA", (w, h), (0, 0, 0, 0))
        od = ImageDraw.Draw(ol)
        od.rounded_rectangle(
            [x0 + 1, y0 + 1, x1 - 1, y1 - 1],
            radius=max(1.0, radius - 1),
            outline=outline,
            width=outline_width,
        )
        canvas = Image.alpha_composite(canvas, ol)
    return canvas


def build_plaud_note_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # Subtle ambient silver-amber glow
    aura = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    ad = ImageDraw.Draw(aura)
    ad.ellipse([s * 0.16, s * 0.16, s * 0.84, s * 0.84], fill=(217, 119, 6, 36))
    canvas = Image.alpha_composite(canvas, aura.filter(ImageFilter.GaussianBlur(radius=34 * scale)))

    # Ultra-slim anodized metallic card body (Plaud Note silhouette)
    card_box = (s * 0.22, s * 0.13, s * 0.78, s * 0.87)
    canvas = draw_rounded_gradient(
        canvas,
        card_box,
        radius=28 * scale,
        top_color=(52, 60, 74, 255),
        bottom_color=(24, 29, 38, 255),
        outline=(255, 255, 255, 68),
        outline_width=int(2.2 * scale),
        shadow_alpha=90,
        shadow_offset_y=12 * scale,
        shadow_blur=18 * scale,
    )

    # Brushed chamfer inner frame
    d = ImageDraw.Draw(canvas)
    pad = 10 * scale
    d.rounded_rectangle(
        [card_box[0] + pad, card_box[1] + pad, card_box[2] - pad, card_box[3] - pad],
        radius=20 * scale,
        outline=(255, 255, 255, 26),
        width=int(1.2 * scale),
    )

    # Tactile top mode switch (Call / Ambient) + red/amber status LED
    sw_x0, sw_y0, sw_x1, sw_y1 = s * 0.34, s * 0.22, s * 0.50, s * 0.275
    d.rounded_rectangle([sw_x0, sw_y0, sw_x1, sw_y1], radius=8 * scale, fill=(14, 18, 24, 230), outline=(255, 255, 255, 38), width=scale)
    d.ellipse([sw_x0 + 5 * scale, sw_y0 + 4 * scale, sw_x0 + 18 * scale, sw_y1 - 4 * scale], fill=(245, 158, 11, 255))

    # Recording jewel LED
    led_cx, led_cy = s * 0.64, s * 0.248
    led_glow = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    lg = ImageDraw.Draw(led_glow)
    lg.ellipse([led_cx - 14 * scale, led_cy - 14 * scale, led_cx + 14 * scale, led_cy + 14 * scale], fill=(239, 68, 68, 130))
    canvas = Image.alpha_composite(canvas, led_glow.filter(ImageFilter.GaussianBlur(radius=7 * scale)))
    d = ImageDraw.Draw(canvas)
    d.ellipse([led_cx - 5.5 * scale, led_cy - 5.5 * scale, led_cx + 5.5 * scale, led_cy + 5.5 * scale], fill=(248, 113, 113, 255))

    # Signature concentric acoustic mic ring
    cx, cy = s * 0.50, s * 0.56
    for r_mult, alpha in [(0.145, 44), (0.102, 74), (0.060, 120)]:
        r = s * r_mult
        d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(212, 224, 240, alpha), width=int(2.0 * scale))

    # Center tactile button dot
    br = s * 0.032
    d.ellipse([cx - br, cy - br, cx + br, cy + br], fill=(245, 158, 11, 235))

    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_ai_passport_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # Teal-indigo glow
    aura = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    ad = ImageDraw.Draw(aura)
    ad.ellipse([s * 0.16, s * 0.16, s * 0.84, s * 0.84], fill=(14, 138, 126, 42))
    canvas = Image.alpha_composite(canvas, aura.filter(ImageFilter.GaussianBlur(radius=34 * scale)))

    # Card badge body
    card_box = (s * 0.23, s * 0.14, s * 0.77, s * 0.86)
    canvas = draw_rounded_gradient(
        canvas,
        card_box,
        radius=26 * scale,
        top_color=(24, 44, 78, 255),
        bottom_color=(13, 112, 106, 255),
        outline=(255, 255, 255, 76),
        outline_width=int(2.2 * scale),
        shadow_alpha=88,
        shadow_offset_y=11 * scale,
        shadow_blur=18 * scale,
    )

    d = ImageDraw.Draw(canvas)
    # Lanyard slot at top
    d.rounded_rectangle([s * 0.41, s * 0.185, s * 0.59, s * 0.215], radius=6 * scale, fill=(10, 18, 32, 200), outline=(255, 255, 255, 45), width=scale)

    # Mini OLED display screen inside card
    scr_box = (s * 0.30, s * 0.27, s * 0.70, s * 0.54)
    d.rounded_rectangle(scr_box, radius=14 * scale, fill=(8, 15, 26, 245), outline=(45, 212, 191, 95), width=int(1.6 * scale))

    # Glowing 5-bar waveform inside OLED screen
    bar_hs = [16, 30, 42, 28, 18]
    bw = 7 * scale
    gap = 6 * scale
    total_w = len(bar_hs) * bw + (len(bar_hs) - 1) * gap
    sx = s * 0.50 - total_w / 2.0
    sy = (scr_box[1] + scr_box[3]) / 2.0
    for idx, bh_base in enumerate(bar_hs):
        bh = bh_base * scale * 0.88
        x0 = sx + idx * (bw + gap)
        col = (45, 212, 191, 255) if idx != 2 else (167, 243, 208, 255)
        d.rounded_rectangle([x0, sy - bh / 2, x0 + bw, sy + bh / 2], radius=bw / 2, fill=col)

    # Tactile highlight key button below screen
    cx, cy = s * 0.50, s * 0.70
    kr = s * 0.075
    d.ellipse([cx - kr, cy - kr, cx + kr, cy + kr], fill=(255, 255, 255, 32), outline=(255, 255, 255, 95), width=int(1.6 * scale))
    ir = s * 0.032
    d.ellipse([cx - ir, cy - ir, cx + ir, cy + ir], fill=(45, 212, 191, 245))

    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_voice_memos_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # Soft coral glow
    aura = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    ad = ImageDraw.Draw(aura)
    ad.ellipse([s * 0.14, s * 0.14, s * 0.86, s * 0.86], fill=(229, 72, 77, 46))
    canvas = Image.alpha_composite(canvas, aura.filter(ImageFilter.GaussianBlur(radius=34 * scale)))

    # Crisp Apple Voice Memos style squircle (crimson -> warm rose)
    box = (s * 0.15, s * 0.15, s * 0.85, s * 0.85)
    canvas = draw_rounded_gradient(
        canvas,
        box,
        radius=44 * scale,
        top_color=(244, 63, 94, 255),
        bottom_color=(190, 24, 60, 255),
        outline=(255, 255, 255, 90),
        outline_width=int(2.4 * scale),
        shadow_alpha=85,
        shadow_offset_y=12 * scale,
        shadow_blur=18 * scale,
    )

    # Frosted dark inner wave capsule
    d = ImageDraw.Draw(canvas)
    pad = 16 * scale
    d.rounded_rectangle(
        [box[0] + pad, box[1] + pad, box[2] - pad, box[3] - pad],
        radius=30 * scale,
        fill=(18, 16, 24, 210),
        outline=(255, 255, 255, 34),
        width=scale,
    )

    # Iconic symmetrical Voice Memos waveform
    heights = [14, 22, 34, 54, 78, 102, 128, 92, 62, 114, 84, 48, 28, 18]
    bw = 4.6 * scale
    gap = 4.2 * scale
    total_w = len(heights) * bw + (len(heights) - 1) * gap
    sx = s * 0.50 - total_w / 2.0
    cy = s * 0.50
    for idx, h in enumerate(heights):
        bh = h * scale * 0.68
        x0 = sx + idx * (bw + gap)
        col = (255, 99, 120, 255) if 4 <= idx <= 9 else (255, 255, 255, 235)
        d.rounded_rectangle([x0, cy - bh / 2, x0 + bw, cy + bh / 2], radius=bw / 2, fill=col)

    # Center crimson playhead needle
    d.rounded_rectangle([s * 0.495, s * 0.27, s * 0.505, s * 0.73], radius=2 * scale, fill=(255, 75, 92, 240))

    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_watch_iphone_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # iPhone silhouette behind on left
    phone_box = (s * 0.17, s * 0.14, s * 0.59, s * 0.84)
    canvas = draw_rounded_gradient(
        canvas,
        phone_box,
        radius=26 * scale,
        top_color=(30, 43, 88, 255),
        bottom_color=(15, 23, 42, 255),
        outline=(255, 255, 255, 72),
        outline_width=int(2.2 * scale),
        shadow_alpha=80,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Dynamic Island pill on iPhone
    d.rounded_rectangle([s * 0.31, s * 0.18, s * 0.45, s * 0.21], radius=5 * scale, fill=(8, 12, 20, 240))
    # Phone screen glow waves
    for idx, bh in enumerate([18, 34, 46, 30, 18]):
        x0 = s * 0.29 + idx * 14 * scale
        d.rounded_rectangle([x0, s * 0.47 - bh * scale * 0.5, x0 + 6 * scale, s * 0.47 + bh * scale * 0.5], radius=3 * scale, fill=(45, 212, 191, 210))

    # Apple Watch overlapping bottom-right
    # Bands
    d.rounded_rectangle([s * 0.56, s * 0.28, s * 0.72, s * 0.88], radius=14 * scale, fill=(51, 65, 85, 240))
    watch_box = (s * 0.47, s * 0.36, s * 0.81, s * 0.76)
    canvas = draw_rounded_gradient(
        canvas,
        watch_box,
        radius=24 * scale,
        top_color=(71, 85, 105, 255),
        bottom_color=(30, 41, 59, 255),
        outline=(255, 255, 255, 95),
        outline_width=int(2.2 * scale),
        shadow_alpha=95,
        shadow_offset_y=8 * scale,
        shadow_blur=14 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Watch screen
    d.rounded_rectangle([s * 0.505, s * 0.395, s * 0.775, s * 0.725], radius=17 * scale, fill=(9, 13, 22, 255))
    # Emerald acoustic capture orb on Watch
    wcx, wcy = s * 0.64, s * 0.56
    r_orb = s * 0.082
    d.ellipse([wcx - r_orb, wcy - r_orb, wcx + r_orb, wcy + r_orb], fill=(14, 165, 145, 255))
    r_dot = s * 0.028
    d.ellipse([wcx - r_dot, wcy - r_dot, wcx + r_dot, wcy + r_dot], fill=(255, 255, 255, 245))

    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_usb_recorder_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    d = ImageDraw.Draw(canvas)

    # USB-C plug tip at bottom
    d.rounded_rectangle([s * 0.43, s * 0.75, s * 0.57, s * 0.87], radius=6 * scale, fill=(148, 163, 184, 255), outline=(255, 255, 255, 90), width=scale)

    # Anodized silver-teal recorder stick
    body = (s * 0.33, s * 0.16, s * 0.67, s * 0.78)
    canvas = draw_rounded_gradient(
        canvas,
        body,
        radius=20 * scale,
        top_color=(15, 118, 110, 255),
        bottom_color=(20, 45, 72, 255),
        outline=(255, 255, 255, 78),
        outline_width=int(2.2 * scale),
        shadow_alpha=85,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Mic grille dots at top
    for row in range(3):
        for col in range(5):
            gx = s * 0.40 + col * 12 * scale
            gy = s * 0.23 + row * 11 * scale
            d.ellipse([gx - 2.5 * scale, gy - 2.5 * scale, gx + 2.5 * scale, gy + 2.5 * scale], fill=(203, 213, 225, 175))
    # OLED display strip
    d.rounded_rectangle([s * 0.39, s * 0.40, s * 0.61, s * 0.56], radius=8 * scale, fill=(10, 16, 28, 240))
    for i, bh in enumerate([10, 20, 28, 18, 12]):
        x0 = s * 0.43 + i * 8.5 * scale
        d.rounded_rectangle([x0, s * 0.48 - bh * scale * 0.4, x0 + 4 * scale, s * 0.48 + bh * scale * 0.4], radius=2 * scale, fill=(45, 212, 191, 245))
    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_feishu_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))

    # Crisp squircle tile
    box = (s * 0.15, s * 0.15, s * 0.85, s * 0.85)
    canvas = draw_rounded_gradient(
        canvas,
        box,
        radius=42 * scale,
        top_color=(244, 251, 255, 255),
        bottom_color=(226, 244, 255, 255),
        outline=(14, 165, 233, 72),
        outline_width=int(2.2 * scale),
        shadow_alpha=68,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )

    d = ImageDraw.Draw(canvas)
    # Feishu/Lark inspired geometric twin-wing origami mark (sky cyan + azure teal)
    wing_top = [
        (s * 0.28, s * 0.42),
        (s * 0.72, s * 0.27),
        (s * 0.56, s * 0.54),
        (s * 0.36, s * 0.50),
    ]
    wing_bot = [
        (s * 0.34, s * 0.53),
        (s * 0.70, s * 0.48),
        (s * 0.44, s * 0.74),
        (s * 0.30, s * 0.63),
    ]
    wing_accent = [
        (s * 0.44, s * 0.48),
        (s * 0.72, s * 0.27),
        (s * 0.70, s * 0.48),
        (s * 0.52, s * 0.58),
    ]
    d.polygon(wing_top, fill=(0, 214, 185, 255))
    d.polygon(wing_bot, fill=(51, 112, 255, 255))
    d.polygon(wing_accent, fill=(20, 184, 224, 235))
    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_obsidian_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    box = (s * 0.15, s * 0.15, s * 0.85, s * 0.85)
    canvas = draw_rounded_gradient(
        canvas,
        box,
        radius=42 * scale,
        top_color=(42, 34, 78, 255),
        bottom_color=(22, 18, 44, 255),
        outline=(167, 139, 250, 82),
        outline_width=int(2.2 * scale),
        shadow_alpha=78,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Faceted crystal prism
    left_face = [(s * 0.50, s * 0.24), (s * 0.30, s * 0.48), (s * 0.44, s * 0.76), (s * 0.52, s * 0.52)]
    right_face = [(s * 0.50, s * 0.24), (s * 0.70, s * 0.52), (s * 0.58, s * 0.76), (s * 0.44, s * 0.76), (s * 0.52, s * 0.52)]
    top_facet = [(s * 0.50, s * 0.24), (s * 0.66, s * 0.40), (s * 0.52, s * 0.52), (s * 0.36, s * 0.41)]
    d.polygon(left_face, fill=(109, 40, 217, 255))
    d.polygon(right_face, fill=(139, 92, 246, 255))
    d.polygon(top_facet, fill=(196, 181, 253, 245))
    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_notebooklm_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    box = (s * 0.15, s * 0.15, s * 0.85, s * 0.85)
    canvas = draw_rounded_gradient(
        canvas,
        box,
        radius=42 * scale,
        top_color=(240, 253, 250, 255),
        bottom_color=(209, 250, 229, 255),
        outline=(13, 148, 136, 75),
        outline_width=int(2.2 * scale),
        shadow_alpha=68,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Concentric audio-arc waves like NotebookLM audio overview
    cx, cy = s * 0.50, s * 0.66
    for idx, r in enumerate([s * 0.28, s * 0.20, s * 0.12]):
        col = [(15, 118, 110, 255), (16, 185, 129, 255), (30, 43, 88, 255)][idx]
        d.arc([cx - r, cy - r, cx + r, cy + r], start=200, end=340, fill=col, width=int(13 * scale))
    d.ellipse([cx - 10 * scale, cy - 10 * scale, cx + 10 * scale, cy + 10 * scale], fill=(15, 118, 110, 255))
    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def build_empty_wave_asset(width: int = 480, height: int = 300) -> Image.Image:
    scale = 2
    w, h = width * scale, height * scale
    canvas = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(canvas)
    cx, cy = w * 0.5, h * 0.5

    # Soft concentric acoustic ripples
    for radius, alpha in [(125, 24), (92, 42), (62, 66)]:
        r = radius * scale
        d.ellipse([cx - r, cy - r, cx + r, cy + r], outline=(14, 138, 126, alpha), width=int(2.0 * scale))

    # Central floating bean emblem
    card = (cx - 46 * scale, cy - 52 * scale, cx + 46 * scale, cy + 52 * scale)
    canvas = draw_rounded_gradient(
        canvas,
        card,
        radius=36 * scale,
        top_color=(14, 138, 126, 235),
        bottom_color=(30, 43, 88, 240),
        outline=(255, 255, 255, 90),
        outline_width=int(2 * scale),
        shadow_alpha=64,
        shadow_offset_y=8 * scale,
        shadow_blur=14 * scale,
    )
    d = ImageDraw.Draw(canvas)
    bars = [16, 30, 42, 28, 16]
    bw = 5 * scale
    gap = 4.5 * scale
    tw = len(bars) * bw + (len(bars) - 1) * gap
    sx = cx - tw / 2.0
    for idx, bh in enumerate(bars):
        x0 = sx + idx * (bw + gap)
        d.rounded_rectangle([x0, cy - bh * scale * 0.5, x0 + bw, cy + bh * scale * 0.5], radius=bw / 2, fill=(236, 253, 245, 245))
    return canvas.resize((width, height), Image.Resampling.LANCZOS)


def build_gdrive_asset(size: int = 256) -> Image.Image:
    scale = 3
    s = size * scale
    canvas = Image.new("RGBA", (s, s), (0, 0, 0, 0))
    box = (s * 0.15, s * 0.15, s * 0.85, s * 0.85)
    canvas = draw_rounded_gradient(
        canvas,
        box,
        radius=42 * scale,
        top_color=(248, 250, 255, 255),
        bottom_color=(232, 240, 254, 255),
        outline=(59, 130, 246, 75),
        outline_width=int(2.2 * scale),
        shadow_alpha=68,
        shadow_offset_y=10 * scale,
        shadow_blur=16 * scale,
    )
    d = ImageDraw.Draw(canvas)
    # Clean geometric triangular ribbon prism
    d.polygon([(s * 0.44, s * 0.28), (s * 0.56, s * 0.28), (s * 0.74, s * 0.60), (s * 0.62, s * 0.60)], fill=(250, 204, 21, 255))
    d.polygon([(s * 0.44, s * 0.28), (s * 0.50, s * 0.39), (s * 0.32, s * 0.71), (s * 0.26, s * 0.60)], fill=(16, 185, 129, 255))
    d.polygon([(s * 0.32, s * 0.71), (s * 0.68, s * 0.71), (s * 0.74, s * 0.60), (s * 0.38, s * 0.60)], fill=(37, 99, 235, 255))
    return canvas.resize((size, size), Image.Resampling.LANCZOS)


def main() -> int:
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    builders = {
        "device_plaud_note.png": build_plaud_note_asset(),
        "device_ai_passport.png": build_ai_passport_asset(),
        "device_apple_voice_memos.png": build_voice_memos_asset(),
        "device_apple_watch_iphone.png": build_watch_iphone_asset(),
        "device_usb_recorder.png": build_usb_recorder_asset(),
        "ecosystem_feishu.png": build_feishu_asset(),
        "ecosystem_obsidian.png": build_obsidian_asset(),
        "ecosystem_notebooklm.png": build_notebooklm_asset(),
        "ecosystem_gdrive.png": build_gdrive_asset(),
        "studio_empty_wave.png": build_empty_wave_asset(),
    }
    for filename, img in builders.items():
        target = OUT_DIR / filename
        img.save(target, format="PNG")
        print(f"Generated {target.relative_to(REPO_ROOT)} ({img.width}x{img.height})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
