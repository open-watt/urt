"""Encode a BK7258 application for its flash slot: the flash controller checks a CRC-16 behind every 32 bytes."""

from pathlib import Path
import subprocess
import sys
import tempfile


def crc_table():
    table = []
    for value in range(256):
        value <<= 8
        for _ in range(8):
            value = (value << 1) ^ (0x8005 if value & 0x8000 else 0)
        table.append(value & 0xffff)
    return table


CRC = crc_table()


def encode(image):
    image += b"\xff" * (-len(image) % 32)
    out = bytearray()
    for start in range(0, len(image), 32):
        block = image[start:start + 32]
        crc = 0xffff
        for byte in block:
            crc = (crc << 8 & 0xffff) ^ CRC[crc >> 8 ^ byte]
        out += block + crc.to_bytes(2, "big")
    return bytes(out)


def pack(image, limit=None):
    # The boot ROM's download mode looks for this name in the vector table.
    # On the BK7239N that table follows 4 KB of settings.
    if b"BK7236\0\0" not in (image[0x100:0x108], image[0x1100:0x1108]):
        raise ValueError("BK7236 marker missing at offset 0x100")
    packed = encode(image)
    if limit is not None and len(packed) > limit:
        raise ValueError(f"image needs {len(packed)} bytes of flash, slot holds {limit}")
    return packed


def main(objcopy, elf, output, limit=None):
    with tempfile.TemporaryDirectory(dir=Path(output).parent) as folder:
        raw = Path(folder) / "raw"
        subprocess.run([objcopy, "-O", "binary", elf, raw], check=True)
        packed = Path(folder) / "packed"
        packed.write_bytes(pack(raw.read_bytes(), int(limit, 0) if limit else None))
        packed.replace(output)


if __name__ == "__main__":
    main(*sys.argv[1:])
