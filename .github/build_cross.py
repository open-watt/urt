"""Build each platform in its own make invocation and report only checked artifacts."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import subprocess
import sys


def build(platform, log):
    obj = Path("obj") / (platform + "_unittest")
    image = Path("bin") / (platform + "_unittest") / "urt_test"

    with log.open("w") as output:
        def run(*args, source=None):
            result = subprocess.run(args, input=source, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            output.write(result.stdout)
            result.check_returncode()
            return result.stdout

        run("make", "PLATFORM=" + platform, "CONFIG=unittest")
        if platform in ("bl618", "bl808"):
            flash = obj / "flash.o"
            run("make", "-f", "Makefile", "-f", "-", "PLATFORM=" + platform, "CONFIG=release", "flash-object",
                source=f"flash-object: ; $(DC) $(DFLAGS) -c -of{flash} src/urt/driver/bl_common/flash.d\n")
            relocations = run("riscv64-unknown-elf-objdump", "-r", "-j", ".ramfunc", flash)
            if "bl_common5flash" not in relocations or re.search(r"__riscv_(save|restore)_", relocations):
                raise ValueError("Missing flash relocations or RAM code calls a flash register helper")
        elif platform == "rtl8720":
            run("python3", "tools/tests/rtl8720_image.py", image.with_suffix(".bin"))
            wlan = Path("bin/rtl8720_wlan/urt_test")
            run("make", "PLATFORM=rtl8720", "CONFIG=unittest", "AMEBA_WLAN=1",
                "OBJDIR=obj/rtl8720_wlan", "TARGETDIR=bin/rtl8720_wlan")
            run("python3", "tools/tests/rtl8720_image.py", wlan.with_suffix(".bin"))
            run("python3", "tools/tests/rtl8720_wlan_symbols.py", wlan)
        elif platform in ("bk7239n", "bk7258"):
            run("python3", "tools/tests/bk7258_image.py", platform, image.with_suffix(".bin"))
            wlan = Path("bin") / (platform + "_wlan") / "urt_test"
            run("make", "PLATFORM=" + platform, "CONFIG=unittest", "BK7258_WLAN=1", f"OBJDIR=obj/{platform}_wlan", f"TARGETDIR={wlan.parent}")
            run("python3", "tools/tests/bk7258_image.py", platform, wlan.with_suffix(".bin"))
        elif platform == "rp2040":
            raw = run("make", "-s", "-f", "platforms.mk", "-f", "-", "PLATFORM=cortex-m0plus",
                      "URT_NOBUILD_GOALS=flags", "flags", source='flags: ; @echo "$(DFLAGS)"\n')
            flags = (obj / "build.flags").read_text()
            for flag in ("-mtriple=thumbv6m-none-eabi", "-float-abi=soft", "-mattr=+strict-align"):
                if flag not in raw.split() or flag not in flags.split():
                    raise ValueError("Missing Cortex-M0+ flag " + flag)
            if "thumb/v6-m/nofp/libgcc.a" not in flags:
                raise ValueError("Missing soft-float libgcc")
            run("arm-none-eabi-readelf", "-A", image)
            run("python3", "platforms/rp2/boot2_crc.py", "--check", image.with_suffix(".bin"))
        elif platform == "rp2350":
            run("python3", "tools/tests/rp2350_tls.py")

    if platform == "ipq6010":
        return None
    if platform in ("esp32", "esp32-s3"):
        files = [obj / "urt_test.bc"]
    elif platform == "esp32-p4":
        files = [obj / "urt_test.o"]
    else:
        files = [image, image.with_suffix(".bin")]

    # Preserve the platform directory in each archive without picking up sibling builds.
    archive = Path("artifacts") / platform
    directory = archive / obj.name
    directory.mkdir(parents=True, exist_ok=True)
    for path in files:
        if not path.stat().st_size:
            raise ValueError(f"Empty artifact {path}")
        (directory / path.name).hardlink_to(path)
    return archive


def main(platforms):
    if not 1 <= len(platforms) <= 3 or len(set(platforms)) != len(platforms):
        raise ValueError("Expected one to three distinct targets")
    failed = False
    logs = [Path(os.environ["RUNNER_TEMP"]) / (platform + ".log") for platform in platforms]
    with ThreadPoolExecutor(max_workers=2) as pool:
        builds = [pool.submit(build, platform, log) for platform, log in zip(platforms, logs)]
        for index, (platform, future) in enumerate(zip(platforms, builds)):
            try:
                archive = future.result()
                if archive:
                    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
                        print(f"artifact{index}={archive}", file=output)
            except Exception as error:
                failed = True
                print(f"::error::{platform} failed: {error}")
            print(f"::group::{platform}")
            if logs[index].exists():
                print(logs[index].read_text(errors="replace"))
            print("::endgroup::")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
