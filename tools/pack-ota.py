#!/usr/bin/env python3
"""Build a deterministic, stored ZIP from a signed application bundle."""

import os
import shutil
import stat
import sys
import zipfile
from pathlib import Path

app, output = map(Path, sys.argv[1:])
if app.name != "SwanBar.app" or app.is_symlink() or not app.is_dir():
    raise SystemExit("Expected a real SwanBar.app directory")

entries = []
names = set()
total = 0
for path in sorted(app.rglob("*")):
    metadata = path.lstat()
    if stat.S_ISDIR(metadata.st_mode):
        continue
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
        raise SystemExit(f"Unsupported OTA entry: {path}")
    name = path.relative_to(app.parent).as_posix()
    if (not name.isascii() or "\\" in name or ":" in name
            or any(ord(c) < 32 or ord(c) == 127 for c in name)
            or name.lower() in names or len(name) > 1024):
        raise SystemExit(f"Unsupported OTA path: {name!r}")
    names.add(name.lower())
    total += metadata.st_size
    if total > 500 * 1024 * 1024 or len(entries) == 8192:
        raise SystemExit("OTA archive exceeds its bounds")
    mode = 0o755 if metadata.st_mode & 0o111 else 0o644
    entries.append((path, name, mode))

if not entries:
    raise SystemExit("The app bundle is empty")
created = False
try:
    with output.open("xb") as result:
        created = True
        with zipfile.ZipFile(result, "w", compression=zipfile.ZIP_STORED, allowZip64=False) as archive:
            for path, name, mode in entries:
                descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(descriptor, "rb") as source:
                    metadata = os.fstat(source.fileno())
                    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                        raise SystemExit(f"Unsupported OTA entry: {path}")
                    entry = zipfile.ZipInfo(name)
                    entry.create_system = 3
                    entry.external_attr = (stat.S_IFREG | mode) << 16
                    with archive.open(entry, "w") as destination:
                        shutil.copyfileobj(source, destination)
except BaseException:
    if created:
        output.unlink()
    raise
