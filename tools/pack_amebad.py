"""Build the KM4 image2 component consumed by the AmebaD bootloader."""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile


def segment(address, data):
    return struct.pack("<8sII", b"81958711", len(data), address) + b"\xff" * 16 + data


def pack(xip, ram, limit=None):
    xip += bytes(-len(xip) % 16)
    ram += bytes(-len(ram) % 16)
    image = segment(0x0e000020, xip) + segment(0x10005000, ram) + segment(0x02000020, b"")
    image += b"\xff" * (-len(image) % 4096)
    if limit is not None and len(image) > limit:
        raise ValueError(f"KM4 component needs {len(image)} bytes, board allows {limit}")
    return image


def main(objcopy, elf, output, limit=None):
    with tempfile.TemporaryDirectory(dir=Path(output).parent) as folder:
        def extract(name, *flags):
            target = Path(folder) / name
            subprocess.run([objcopy, "-O", "binary", *flags, elf, target], check=True)
            return target.read_bytes()

        xip = extract("xip", "-R", ".data", "-R", ".tdata")
        ram = extract("ram", "-j", ".data", "-j", ".tdata")
        packed = Path(folder) / "image"
        packed.write_bytes(pack(xip, ram, int(limit) if limit else None))
        packed.replace(output)


if __name__ == "__main__":
    main(*sys.argv[1:])
