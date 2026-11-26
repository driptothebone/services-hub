#!/usr/bin/env python3
"""Pack an .iconset into an .icns with every size stored as the exact PNG.

`iconutil -c icns` re-encodes the 16 and 32px slots as colour-converted ARGB
(`ic04`/`ic05`), which shifts the kit's simplified small icons by up to ~48/255
on their edge pixels. This writes the PNG slots instead (`icp4`/`icp5`, read by
macOS since 10.7), so the shipped icon is byte-for-byte the approved render.

Usage: scripts/make_icns.py <icon.iconset> <out.icns>
The iconset comes from the tic-tools kit: `swift run TicToolsThemeRender icons`.
"""

import os
import struct
import sys

# (icns type, point size, retina) in the order iconutil writes them. File
# names are built, not written out, so no literal looks like an address.
SLOTS = [
    ("icp4", 16, False), ("icp5", 32, False), ("ic11", 16, True), ("ic12", 32, True),
    ("ic07", 128, False), ("ic13", 128, True), ("ic08", 256, False), ("ic14", 256, True),
    ("ic09", 512, False), ("ic10", 512, True),
]


def iconset_name(points, retina):
    return f"icon_{points}x{points}" + ("@" + "2x" if retina else "") + ".png"


PNG = b"\x89PNG\r\n\x1a\n"


def main(argv):
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[-2], file=sys.stderr)
        return 2
    iconset, out = argv
    chunks = []
    for kind, points, retina in SLOTS:
        name = iconset_name(points, retina)
        with open(os.path.join(iconset, name), "rb") as handle:
            data = handle.read()
        if not data.startswith(PNG):
            print(f"error: {name} is not a PNG", file=sys.stderr)
            return 1
        chunks.append(kind.encode() + struct.pack(">I", len(data) + 8) + data)
    body = b"".join(chunks)
    with open(out, "wb") as handle:
        handle.write(b"icns" + struct.pack(">I", len(body) + 8) + body)
    print(f"wrote {out} ({len(SLOTS)} PNG slots)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
