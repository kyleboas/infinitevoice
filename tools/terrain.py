#!/usr/bin/env python3
"""Build App/terrain.bin: the highest ground in every 0.05 degree square, so the AI controller keeps you above it.

Source: NOAA ETOPO1 ice surface, cell registered (public domain), the raw file in etopo1_ice_c_i2.zip:
  https://www.ngdc.noaa.gov/mgg/global/relief/ETOPO1/data/ice_surface/cell_registered/binary/
  python3 tools/terrain.py etopo1_ice_c_i2.zip > App/terrain.bin

The world is 36 x 18 tiles of 10 degrees, west to east from 180W, then north to south from 90N. The file
starts with 649 little-endian UInt32 offsets (tile i is between offsets i and i + 1; empty = all sea). Each tile is
deflated: 200 x 200 bytes, west to east then north to south, each the highest ground in units of 128 ft, rounded up.
"""
import array, math, struct, sys, zipfile, zlib

WIDTH, TILE, CELL = 21600, 600, 3   # ETOPO1 is one value per minute: 3 to a square
with zipfile.ZipFile(sys.argv[1]) as z:
    source = z.open(next(n for n in z.namelist() if n.endswith(".bin")))
    tiles = []
    for _ in range(18):
        squares = [bytearray() for _ in range(36)]
        for _ in range(TILE // CELL):
            rows = array.array("h", source.read(WIDTH * 2 * CELL))
            if sys.byteorder == "big":
                rows.byteswap()
            # Highest of the rows, then of each run of columns.
            high = list(map(max, *(rows[i * WIDTH:(i + 1) * WIDTH] for i in range(CELL))))
            high = list(map(max, *(high[i::CELL] for i in range(CELL))))
            line = bytes(max(0, math.ceil(m * 3.28084 / 128)) for m in high)
            for i in range(36):
                squares[i] += line[i * 200:(i + 1) * 200]
        for s in squares:
            c = zlib.compressobj(9, zlib.DEFLATED, -15)
            tiles.append(c.compress(bytes(s)) + c.flush() if any(s) else b"")
offsets = [649 * 4]
for t in tiles:
    offsets.append(offsets[-1] + len(t))
sys.stdout.buffer.write(struct.pack("<649I", *offsets) + b"".join(tiles))
