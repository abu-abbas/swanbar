# Draws SwanBar's app icon: a white ring with a horizontal bolt (matching the menu bar's
# connected/disconnected glyph) on a soft blue gradient.
# Usage: python3 tools/make_app_icon.py out.png   (needs Pillow)
# The sizes in SwanBar/Assets.xcassets/AppIcon.appiconset are resized from this 1024x1024 image.
# The bolt is drawn here rather than taken from SF Symbols, which may not be used in app icons.
import sys
from PIL import Image, ImageDraw, ImageFilter

S = 2048  # supersampled canvas, downscaled at the end
k = S / 1024

# Rounded-square body on the macOS icon grid (824pt body on a 1024 canvas).
inset, radius = 100 * k, 185 * k
mask = Image.new("L", (S, S), 0)
ImageDraw.Draw(mask).rounded_rectangle([inset, inset, S - inset, S - inset], radius=radius, fill=255)

# Soft blue diagonal gradient.
top_left, bottom_right = (170, 214, 255), (86, 150, 238)
gradient = Image.new("RGB", (S, S))
px = gradient.load()
for y in range(S):
    for x in range(S):
        t = (x + y) / (2 * (S - 1))
        px[x, y] = tuple(int(top_left[i] + (bottom_right[i] - top_left[i]) * t) for i in range(3))

canvas = Image.new("RGBA", (S, S), (0, 0, 0, 0))
shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
ImageDraw.Draw(shadow).rounded_rectangle([inset, inset + 12 * k, S - inset, S - inset + 12 * k], radius=radius, fill=(20, 40, 90, 80))
canvas.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(16 * k)))
body = Image.new("RGBA", (S, S), (0, 0, 0, 0))
body.paste(gradient, (0, 0), mask)
canvas.alpha_composite(body)

# Glyph: ring plus a horizontal lightning bolt.
glyph = Image.new("RGBA", (S, S), (0, 0, 0, 0))
g = ImageDraw.Draw(glyph)
cx, cy = 512 * k, 512 * k
ring_r, ring_w = 255 * k, 44 * k
g.ellipse([cx - ring_r, cy - ring_r, cx + ring_r, cy + ring_r], outline=(255, 255, 255, 255), width=int(ring_w))

# A classic vertical bolt in a unit box, turned on its side.
vertical = [(0.70, 0.0), (0.04, 0.60), (0.45, 0.60), (0.30, 1.0), (0.96, 0.40), (0.55, 0.40)]
box_w, box_h = 300, 250
bolt = []
for vx, vy in vertical:
    hx, hy = vy, 1 - vx  # rotate 90 degrees
    bolt.append(((512 - box_w / 2 + hx * box_w) * k, (512 - box_h / 2 + hy * box_h) * k))
g.polygon(bolt, fill=(255, 255, 255, 255))

# Very soft shadow under the glyph so it lifts off the light background.
glyph_shadow = Image.new("RGBA", (S, S), (0, 0, 0, 0))
glyph_shadow.paste((30, 70, 150, 70), (0, int(8 * k)), glyph.getchannel("A"))
canvas.alpha_composite(glyph_shadow.filter(ImageFilter.GaussianBlur(10 * k)))
canvas.alpha_composite(glyph)

canvas.resize((1024, 1024), Image.LANCZOS).save(sys.argv[1])
