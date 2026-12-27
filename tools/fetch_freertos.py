"""Install a verified FreeRTOS kernel for standalone MCU builds."""
from hashlib import sha256
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile
from urllib.request import urlopen

VERSION = "11.2.0"
URL = f"https://codeload.github.com/FreeRTOS/FreeRTOS-Kernel/tar.gz/refs/tags/V{VERSION}"
DIGEST = "e148d3a442ac7652c998e0a932c4cc2a3c6abff66a3a0a96a7678c0cd092d41c"


def install(dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        archive = Path(tmp) / "kernel.tar.gz"
        with urlopen(URL, timeout=60) as response, archive.open("wb") as out:
            shutil.copyfileobj(response, out)
        if sha256(archive.read_bytes()).hexdigest() != DIGEST:
            raise ValueError("FreeRTOS kernel checksum mismatch")
        with tarfile.open(archive) as source:
            paths = ("include/", "portable/GCC/RISC-V/", "portable/GCC/ARM_CM7/r0p1/", "portable/GCC/ARM_CM33_NTZ/non_secure/")
            files = {"portable/GCC/ARM7_LPC2000/portmacro.h", "LICENSE.md", "tasks.c", "queue.c", "list.c", "event_groups.c"}
            for member in source:
                name = member.name.partition("/")[2]
                if member.isfile() and (name in files or name.startswith(paths)):
                    source.extract(member, tmp, filter="data")
        tree = Path(tmp) / f"FreeRTOS-Kernel-{VERSION}"
        (tree / ".verified").write_text(DIGEST + "\n")
        try:
            tree.rename(dest)
        except OSError:
            # Concurrent board builds can finish the same download.
            marker = dest / ".verified"
            if not marker.is_file() or marker.read_text().strip() != DIGEST:
                raise


if __name__ == "__main__":
    install(Path(sys.argv[1]))
