#!/usr/bin/env python3
"""Generate deterministic binary fixtures for tests/stdlib_ext.

Run from the repository root:

    python tests/stdlib_ext/make_fixtures.py

The generated files are committed so the Lua tests never require Python.
All images are deliberately tiny and use every PNG scanline filter.
"""

import os
import struct
import wave
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")


def chunk(kind, payload):
    body = kind + payload
    return (struct.pack(">I", len(payload)) + body
            + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF))


def paeth(a, b, c):
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def filtered_rows(rows, bpp, filters):
    out = bytearray()
    previous = bytes(len(rows[0]))
    for y, row in enumerate(rows):
        kind = filters[y % len(filters)]
        encoded = bytearray()
        for i, value in enumerate(row):
            left = row[i - bpp] if i >= bpp else 0
            up = previous[i]
            upper_left = previous[i - bpp] if i >= bpp else 0
            if kind == 0:
                predictor = 0
            elif kind == 1:
                predictor = left
            elif kind == 2:
                predictor = up
            elif kind == 3:
                predictor = (left + up) // 2
            else:
                predictor = paeth(left, up, upper_left)
            encoded.append((value - predictor) & 0xFF)
        out.append(kind)
        out.extend(encoded)
        previous = row
    return bytes(out)


def zlib_stored(raw):
    """Wrap raw bytes in a zlib stream made of stored deflate blocks."""
    out = bytearray(b"\x78\x01")
    pos = 0
    while pos < len(raw):
        piece = raw[pos:pos + 65535]
        final = 1 if pos + len(piece) >= len(raw) else 0
        out.append(final)
        out += struct.pack("<HH", len(piece), (~len(piece)) & 0xFFFF)
        out += piece
        pos += len(piece)
    out += struct.pack(">I", zlib.adler32(raw) & 0xFFFFFFFF)
    return bytes(out)


def write_png(name, width, height, bit_depth, color_type, raw,
              palette=None, transparency=None, idat=None):
    payload = b""
    payload += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height,
                                         bit_depth, color_type, 0, 0, 0))
    if palette is not None:
        payload += chunk(b"PLTE", palette)
    if transparency is not None:
        payload += chunk(b"tRNS", transparency)
    payload += chunk(b"IDAT", idat if idat is not None else zlib.compress(raw, 9))
    payload += chunk(b"IEND", b"")
    with open(os.path.join(FIXTURES, name), "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n" + payload)


def make_rgba():
    width, height = 4, 4
    rows = []
    for y in range(height):
        row = bytearray()
        for x in range(width):
            row += bytes((x * 60, y * 60, 255 - x * 40, 255 - y * 50))
        rows.append(bytes(row))
    write_png("rgba.png", width, height, 8, 6,
              filtered_rows(rows, 4, [0, 1, 2, 3, 4]))


def make_rgb():
    width, height = 2, 2
    rows = [
        bytes((255, 0, 0, 0, 255, 0)),
        bytes((0, 0, 255, 10, 20, 30)),
    ]
    write_png("rgb.png", width, height, 8, 2,
              filtered_rows(rows, 3, [4, 1]))


def make_palette():
    width, height = 4, 2
    # 4-bit indices, two pixels per byte.
    rows = [bytes((0x01, 0x23)), bytes((0x32, 0x10))]
    palette = bytes((255, 0, 0, 0, 255, 0, 0, 0, 255, 255, 255, 255))
    transparency = bytes((255, 128, 0, 64))
    write_png("palette.png", width, height, 4, 3,
              filtered_rows(rows, 1, [0, 0]), palette, transparency)


def make_gray2():
    width, height = 4, 2
    # 2-bit grayscale: 0,1,2,3 per row -> 0, 85, 170, 255.
    rows = [bytes((0x1B,)), bytes((0xE4,))]
    write_png("gray2.png", width, height, 2, 0,
              filtered_rows(rows, 1, [3, 4]))


def make_rgb16():
    width, height = 2, 1
    values = (0xFFFF, 0x0000, 0x0000, 0x8000, 0x8000, 0x8000)
    row = struct.pack(">" + "H" * 6, *values)
    write_png("rgb16.png", width, height, 16, 2,
              filtered_rows([row], 6, [0]))


def make_gray_alpha():
    rows = [
        bytes((0, 255, 128, 64)),
        bytes((200, 0, 255, 255)),
    ]
    write_png("graya.png", 2, 2, 8, 4,
              filtered_rows(rows, 2, [2, 3]))


def make_gray1():
    row = bytes((0b10101010,))
    write_png("gray1.png", 8, 1, 1, 0, filtered_rows([row], 1, [0]))


def make_stored():
    rows = [
        bytes((10, 20, 30, 40, 50, 60)),
        bytes((70, 80, 90, 100, 110, 120)),
    ]
    raw = b"".join(b"\x00" + row for row in rows)
    write_png("stored.png", 2, 2, 8, 2, raw, idat=zlib_stored(raw))


def make_dynamic():
    width, height = 16, 16
    rows = []
    for y in range(height):
        row = bytearray()
        for x in range(width):
            row += bytes(((x * 37 + y * 53) % 256,
                          (x * 11 + y * 7) % 256,
                          (x * 5 + y * 13) % 256, 255))
        rows.append(bytes(row))
    raw = filtered_rows(rows, 4, [0, 1, 2, 3, 4])
    write_png("dynamic.png", width, height, 8, 6, raw)


def make_bad_png():
    source = os.path.join(FIXTURES, "rgba.png")
    with open(source, "rb") as handle:
        data = handle.read()
    with open(os.path.join(FIXTURES, "bad.png"), "wb") as handle:
        handle.write(data[:40])


def make_corrupt_png():
    source = os.path.join(FIXTURES, "rgba.png")
    with open(source, "rb") as handle:
        data = bytearray(handle.read())
    pos = 8
    while pos + 12 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        kind = bytes(data[pos + 4:pos + 8])
        if kind == b"IDAT":
            payload = bytearray(data[pos + 8:pos + 8 + length])
            payload[len(payload) // 2] ^= 0xFF
            body = b"IDAT" + bytes(payload)
            replacement = (struct.pack(">I", length) + body
                           + struct.pack(">I", zlib.crc32(body)
                                         & 0xFFFFFFFF))
            data = data[:pos] + replacement + data[pos + 12 + length:]
            break
        pos += 12 + length
    with open(os.path.join(FIXTURES, "corrupt.png"), "wb") as handle:
        handle.write(data)


def make_wav():
    rate = 8000
    channels = 2
    frames = 800
    payload = bytearray()
    for i in range(frames):
        left = (i * 32) % 32768 - 16384
        right = -left
        payload += struct.pack("<hh", left, right)
    with wave.open(os.path.join(FIXTURES, "tone.wav"), "wb") as handle:
        handle.setnchannels(channels)
        handle.setsampwidth(2)
        handle.setframerate(rate)
        handle.writeframes(bytes(payload))


def make_svg():
    with open(os.path.join(FIXTURES, "shape.svg"), "w", encoding="ascii") as f:
        f.write(
            '<svg xmlns="http://www.w3.org/2000/svg" stroke-width="99" '
            'width="120" height="60" viewBox="0 0 240 120">'
            '<rect x="0" y="0" width="240" height="120" fill="#336699"/>'
            '</svg>\n')
    with open(os.path.join(FIXTURES, "viewbox.svg"), "w", encoding="ascii") as f:
        f.write(
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64,32">'
            '<circle cx="32" cy="16" r="8"/></svg>\n')
    with open(os.path.join(FIXTURES, "units.svg"), "w", encoding="ascii") as f:
        f.write(
            '<svg xmlns="http://www.w3.org/2000/svg" width="1in" '
            'height="0.5in"></svg>\n')


def main():
    os.makedirs(FIXTURES, exist_ok=True)
    make_rgba()
    make_rgb()
    make_palette()
    make_gray2()
    make_rgb16()
    make_gray_alpha()
    make_gray1()
    make_stored()
    make_dynamic()
    make_bad_png()
    make_corrupt_png()
    make_wav()
    make_svg()
    print("wrote fixtures to", FIXTURES)


if __name__ == "__main__":
    main()
