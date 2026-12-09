#!/usr/bin/env python3
"""Second step of tool/site_demo_shots.dart: PNG frames to WebP in site/demo."""
import pathlib
import shutil

from PIL import Image

app = pathlib.Path(__file__).resolve().parent.parent
src = app / "build" / "site_demo"
dst = app.parent / "site" / "demo"
pngs = sorted(src.glob("*.png"))
if not pngs or not (src / "layout.json").is_file():
    raise SystemExit(f"nothing in {src}: run tool/site_demo_shots.dart first")
dst.mkdir(parents=True, exist_ok=True)
for old in dst.glob("*.webp"):
    old.unlink()
total = 0
for png in pngs:
    out = dst / (png.stem + ".webp")
    Image.open(png).convert("RGB").save(out, "WEBP", quality=90, method=6)
    total += out.stat().st_size
shutil.copy(src / "layout.json", dst / "layout.json")
print(f"{len(list(dst.glob('*.webp')))} frames, {total // 1024} KiB")
