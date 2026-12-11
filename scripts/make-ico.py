#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""把一张 PNG 转成多尺寸 .ico（给 rcedit 写 exe 图标用）。

用法: python scripts/make-ico.py <源图.png> <输出.ico>

依赖 Pillow（与 make-icon.py 共用），不再依赖 PySide6/Qt。
Pillow 写 ICO 时会为每个尺寸生成一份 PNG 条目（Vista 以后支持），
比 BMP 条目简单且无损。
"""
import sys

from PIL import Image

SIZES = (16, 24, 32, 48, 64, 128, 256)


def main() -> None:
    if len(sys.argv) < 3:
        raise SystemExit("用法: python scripts/make-ico.py <源图.png> <输出.ico>")
    src, dst = sys.argv[1], sys.argv[2]

    with Image.open(src) as im:
        im = im.convert("RGBA")
        im.save(dst, format="ICO", sizes=[(s, s) for s in SIZES])

    print("wrote %s（%d 个尺寸: %s）" % (dst, len(SIZES), ",".join(str(s) for s in SIZES)))


if __name__ == "__main__":
    main()
