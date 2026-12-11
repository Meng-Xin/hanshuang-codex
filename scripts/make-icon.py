#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把一张图做成应用图标（免费版 + 付费版）。

用法:
    python scripts/make-icon.py <源图路径> [--free 输出.png] [--pro 输出.png]
                             [--radius 像素] [--focus 0.5,0.42]

处理：居中裁成正方形 → 缩放 → 可选圆角 → 输出 512 与 256 两个尺寸。
electron-builder 要求图标至少 256×256，512 更稳。
依赖 Pillow（与 make-ico.py 共用），不再依赖 PySide6/Qt。
"""
import argparse
import os
import sys

from PIL import Image, ImageChops, ImageDraw

SIZE = 512


def load_square(src: str, focus_y: float) -> Image.Image:
    """居中裁成正方形。focus_y 控制纵向取景（0=顶部，1=底部）。"""
    im = Image.open(src).convert("RGBA")
    w, h = im.size
    side = min(w, h)
    x = (w - side) // 2
    # 竖图时允许偏向 focus_y，横图则垂直居中
    if h > w:
        y = int((h - side) * max(0.0, min(1.0, focus_y)))
    else:
        y = (h - side) // 2
    return im.crop((x, y, x + side, y + side))


def render(square: Image.Image, radius: int) -> Image.Image:
    out = square.resize((SIZE, SIZE), Image.LANCZOS)
    if radius > 0:
        # 圆角遮罩：与圆角外的透明区域相乘，保留原图自身的透明通道
        mask = Image.new("L", (SIZE, SIZE), 0)
        ImageDraw.Draw(mask).rounded_rectangle(
            (0, 0, SIZE - 1, SIZE - 1), radius=radius, fill=255
        )
        out.putalpha(ImageChops.multiply(out.getchannel("A"), mask))
    return out


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("--free", default="build/icon.png")
    ap.add_argument("--pro", default="build/icon-pro.png")
    ap.add_argument("--radius", type=int, default=0, help="圆角半径（512 尺寸下的像素），0=直角")
    ap.add_argument("--focus", default="0.42", help="竖图纵向取景 0~1，默认 0.42（偏上，留住脸）")
    ap.add_argument("--only", choices=["free", "pro"], help="只出一张")
    args = ap.parse_args()

    focus_y = float(args.focus)
    square = load_square(args.src, focus_y)
    pm = render(square, args.radius)

    targets = []
    if args.only != "pro":
        targets.append(args.free)
    if args.only != "free":
        targets.append(args.pro)

    for out in targets:
        os.makedirs(os.path.dirname(os.path.abspath(out)) or ".", exist_ok=True)
        pm.save(out, "PNG")
        small = out.replace(".png", "-256.png")
        pm.resize((256, 256), Image.LANCZOS).save(small, "PNG")
        print("wrote %s (%dx%d) 与 %s" % (out, SIZE, SIZE, os.path.basename(small)))


if __name__ == "__main__":
    sys.exit(main())
