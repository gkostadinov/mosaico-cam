#!/usr/bin/env python3
"""Builds a side-by-side crop sheet from mosaico-bench --save folders (or app snapshots).

usage: compare_crops.py OUT.png X Y W H FOLDER [FOLDER ...]
Crops the same W x H region (in 4K output pixels) from each folder's 4-super-resolution.png
and labels it with the folder name.
"""
import sys
from pathlib import Path
from PIL import Image, ImageDraw

out, x, y, w, h, *folders = sys.argv[1:]
x, y, w, h = map(int, (x, y, w, h))
tiles = []
for folder in folders:
    path = Path(folder) / "4-super-resolution.png"
    if not path.exists():
        continue
    tile = Image.open(path).convert("RGB").crop((x, y, x + w, y + h))
    label = Path(folder).name.split("-", 1)[-1].replace("_", " ")
    canvas = Image.new("RGB", (w, h + 26), "white")
    canvas.paste(tile, (0, 26))
    ImageDraw.Draw(canvas).text((6, 6), label, fill="black")
    tiles.append(canvas)
cols = min(4, len(tiles))
rows = (len(tiles) + cols - 1) // cols
sheet = Image.new("RGB", (cols * (w + 6), rows * (h + 32)), "white")
for i, tile in enumerate(tiles):
    sheet.paste(tile, ((i % cols) * (w + 6), (i // cols) * (h + 32)))
sheet.save(out)
print(out, sheet.size)
