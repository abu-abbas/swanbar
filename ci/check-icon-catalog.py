"""Validate the macOS icon source rendition matrix without image dependencies."""
import json
import struct
from pathlib import Path

catalog = Path(__file__).resolve().parents[1] / "SwanBar/Assets.xcassets/AppIcon.appiconset"
entries = json.loads((catalog / "Contents.json").read_text())["images"]
expected = {(size, scale, dark) for size in (16, 32, 128, 256, 512) for scale in (1, 2) for dark in (False, True)}
renditions = {}
for entry in entries:
    size = int(entry["size"].split("x")[0])
    scale = int(entry["scale"][0])
    appearance = entry.get("appearances", [])
    assert appearance in ([], [{"appearance": "luminosity", "value": "dark"}])
    assert entry["idiom"] == "mac"
    image = (catalog / entry["filename"]).read_bytes()
    assert image[:16] == b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
    assert struct.unpack(">II", image[16:24]) == (size * scale, size * scale)
    key = (size, scale, bool(appearance))
    assert key not in renditions
    renditions[key] = image
assert renditions.keys() == expected
assert all(renditions[size, scale, False] != renditions[size, scale, True] for size, scale, dark in expected if dark)
