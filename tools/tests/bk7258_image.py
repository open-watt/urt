"""Check the flash encoding and the bootloader's entry table in the actual packed image, independent of the ELF."""

from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from pack_bk7258 import encode, pack


def crc16(block):
    crc = 0xffff
    for byte in block:
        for bit in range(8):
            feedback = (crc >> 15) ^ (byte >> (7 - bit) & 1)
            crc = (crc << 1 & 0xffff) ^ (0x8005 if feedback else 0)
    return crc


# where the vector table sits, and the stack address that starts it
LAYOUT = {"bk7258": (0, 0x2809FC00), "bk7239n": (0x1000, 0x2807F800)}


def check(platform, image):
    assert len(image) % 34 == 0
    plain = bytearray()
    for start in range(0, len(image), 34):
        block, crc = image[start:start + 32], image[start + 32:start + 34]
        assert int.from_bytes(crc, "big") == crc16(block), hex(start)
        plain += block
    entry, stack_top = LAYOUT[platform]
    stack, reset = struct.unpack_from("<II", plain, entry)
    assert stack == stack_top
    assert reset & 1 and 0x02010000 <= reset < 0x02010000 + len(plain)
    assert plain[entry + 0x100:entry + 0x108] == b"BK7236\0\0"


if __name__ == "__main__":
    check(sys.argv[1], Path(sys.argv[2]).read_bytes())

    marked = bytes(0x100) + b"BK7236\0\0"
    assert len(pack(marked, 9 * 34)) == 9 * 34
    pack(bytes(0x1000) + marked)
    assert encode(b"") == b""
    for bad, limit in ((bytes(0x108), None), (marked, 9 * 34 - 1)):
        try:
            pack(bad, limit)
        except ValueError:
            pass
        else:
            raise AssertionError("accepted an image the board cannot run")
