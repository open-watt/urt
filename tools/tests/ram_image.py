"""Check the stored initializer fits both the boot reader and the app slot."""

from pathlib import Path
import sys
import unittest
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from pack_ram_image import pack


class RamImage(unittest.TestCase):
    def encode(self, data, limit):
        image = bytearray(b"boot" + data)
        symbols = dict(_image_start=0, _image_limit=limit, _ram_image_load=4,
                       _ram_image_start=0x2000, _ram_image_end=0x2000 + len(data),
                       _ram_image_deflated=1)
        pack(image, symbols, "deflate")
        self.assertLessEqual(len(image), 4 + len(data))
        self.assertEqual(zlib.decompress(image[4:], -15) if image[1] else image[4:], data)
        return image

    def test_expansion(self):
        self.assertEqual(self.encode(b"x", 256)[1], 0)

    def test_slot_boundary(self):
        data = bytes(5576)
        image = self.encode(data, 128)
        self.assertEqual(image[1], 1)
        self.assertEqual(self.encode(data, len(image)), image)
        with self.assertRaisesRegex(ValueError, "exceeds limit by 1 bytes"):
            self.encode(data, len(image) - 1)


if __name__ == "__main__":
    unittest.main()
