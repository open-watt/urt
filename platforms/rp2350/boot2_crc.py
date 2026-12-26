"""Fill the RP2040 ROM checksum in the last word of boot2."""

import argparse
import struct
from pathlib import Path


def seal(block):
    if len(block) != 256:
        raise ValueError("RP2040 boot2 must be exactly 256 bytes")
    crc = 0xffffffff
    for byte in block[:252]:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc >> 31 else 0)) & 0xffffffff
    return block[:252] + crc.to_bytes(4, "little")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="verify a linked RP2040 binary without modifying it")
    parser.add_argument("path", type=Path)
    args = parser.parse_args()
    data = args.path.read_bytes()
    if args.check:
        if len(data) < 448 or seal(data[:256]) != data[:256]:
            parser.error("missing or invalid RP2040 boot2 checksum")
        sp, pc = struct.unpack_from("<II", data, 256)
        if sp != 0x20042000 or not pc & 1 or not 0x100001C0 <= pc < 0x10000000 + len(data):
            parser.error("invalid RP2040 stack or reset vector")
    else:
        args.path.write_bytes(seal(data))
