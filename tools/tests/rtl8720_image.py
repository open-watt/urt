"""Check the KM4 loader handoff in the actual packed image, independent of the ELF."""

from pathlib import Path
import struct
import sys


def check(image):
    assert len(image) % 4096 == 0
    offset = 0

    def read_segment(address):
        nonlocal offset
        magic, size, dest, reserved = struct.unpack_from("<8sII16s", image, offset)
        assert magic == b"81958711" and reserved == b"\xff" * 16
        assert dest == address and size % 16 == 0
        offset += 32 + size
        assert offset <= len(image)
        return image[offset - size:offset]

    xip = read_segment(0x0e000020)
    ram = read_segment(0x10005000)
    assert not read_segment(0x02000020)
    assert len(image) - offset < 4096 and all(b == 255 for b in image[offset:])
    assert len(ram) <= 0x10076C00 - 0x10005000 - 32768
    entry, wake, vectors, marker = struct.unpack_from("<III8s", ram)
    assert wake == 0 and marker == b"RTKWin\0\xff"
    assert vectors % 512 == 0 and vectors >= 0x10005020
    stack, reset, *handlers = struct.unpack_from("<80I", ram, vectors - 0x10005000)
    assert stack == 0x10076C00 and reset == entry
    assert len(set(handlers[-64:])) == 1 and handlers[-1]
    for pc in [entry, *handlers]:
        if pc:
            assert pc & 1 and 0x0e000020 <= pc < 0x0e000020 + len(xip)


if __name__ == "__main__":
    check(Path(sys.argv[1]).read_bytes())
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from pack_amebad import pack

    limit = 4096
    payload = bytes(limit - 3 * 32)
    assert len(pack(payload, b"", limit)) == limit
    try:
        pack(payload + b"x", b"", limit)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted a padded image beyond the board limit")
