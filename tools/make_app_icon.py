"""Render the SwanBar reference mark into the macOS app icon catalog (Pillow)."""
import json
from pathlib import Path

from PIL import Image, ImageDraw

CATALOG = Path(__file__).resolve().parents[1] / "SwanBar/Assets.xcassets/AppIcon.appiconset"
SCALE = 8

# Coordinates traced from the supplied light and dark branding reference.
def points(vertices):
    return [((x + 12) * SCALE, (y + 30) * SCALE) for x, y in vertices]


def icon(background, foreground):
    canvas = Image.new("RGBA", (128 * SCALE, 128 * SCALE))
    draw = ImageDraw.Draw(canvas)
    draw.rounded_rectangle((100, 100, 924, 924), 184, fill=background)
    draw.polygon(points([
        (16, 40), (47, 40), (53, 41), (59, 45), (65, 53),
        (57, 53), (53, 48), (49, 47), (28, 47), (36, 58), (40, 60),
        (67, 60), (71, 58), (72, 54), (70, 50), (60, 36), (58, 31),
        (58, 25), (61, 19), (66, 15), (72, 13), (78, 13), (84, 15),
        (89, 19), (92, 26), (84, 26), (81, 22), (77, 21), (72, 21),
        (68, 23), (66, 27), (66, 31), (77, 47), (80, 53), (80, 58),
        (77, 63), (72, 67), (67, 68), (40, 68), (35, 67), (30, 64)
    ]), fill=foreground)
    draw.polygon(points([(80, 28), (92, 28), (98, 37), (91, 37)]), fill="#ff8500")
    return canvas


def main():
    images = []
    for dark, background, foreground in [
        (False, "#f7f5f3", "#151823"),
        (True, "#252836", "#ffffff"),
    ]:
        canvas = icon(background, foreground)
        for size in (16, 32, 128, 256, 512):
            for scale in (1, 2):
                suffix = "@2x" if scale == 2 else ""
                prefix = "dark_" if dark else ""
                filename = f"{prefix}icon_{size}x{size}{suffix}.png"
                canvas.resize((size * scale, size * scale), Image.Resampling.LANCZOS).save(CATALOG / filename)
                entry = {"idiom": "mac", "scale": f"{scale}x", "size": f"{size}x{size}", "filename": filename}
                if dark:
                    entry["appearances"] = [{"appearance": "luminosity", "value": "dark"}]
                images.append(entry)
    (CATALOG / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n")


if __name__ == "__main__":
    main()
