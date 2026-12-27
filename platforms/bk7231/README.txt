Beken BK7231 and BK7238 (ARM968E-S, ARMv5TE)
============================================

Silicon capabilities by variant:

  bk7231n   Wi-Fi 802.11b/g/n + BLE 5.0
  bk7231t   Wi-Fi only (no BLE)
  bk7238    Wi-Fi 802.11b/g/n + BLE 5.2 (XH-WB3S)

All three share the same MCU core and most peripherals. SRAM layout differs
(N reserves TCM regions for the BLE stack; T uses full SRAM). They are
NOT interchangeable -- flashing the wrong image will not boot.

Setup
-----

Toolchain (Ubuntu 22.04+):

    # D compiler -- LDC with the official upstream build.
    curl -fsS https://dlang.org/install.sh | bash -s ldc
    source ~/dlang/ldc-*/activate

    # ARM cross-toolchain and picolibc.
    sudo apt-get install gcc-arm-none-eabi picolibc-arm-none-eabi

Flash tool (Python; bundled with OpenBK7231T_App):

    git clone https://github.com/openshwprojects/OpenBK7231T_App
    pip install pyserial    # only dependency hid_download.py needs

The flasher is at OpenBK7231T_App/scripts/hid_download.py -- run it
directly, no install step.

Windows: LDC installer from https://github.com/ldc-developers/ldc/releases;
ARM GNU Toolchain installer from
https://developer.arm.com/downloads/-/arm-gnu-toolchain-downloads.

Build the unittest image
------------------------

From the URT root:

    make PLATFORM=bk7231n CONFIG=unittest
    make PLATFORM=bk7231t CONFIG=unittest
    make PLATFORM=bk7238 CONFIG=unittest

Outputs:

    bin/bk7231n_unittest/urt_test.bin
    bin/bk7231t_unittest/urt_test.bin
    bin/bk7238_unittest/urt_test.bin

Toolchain required: ldc, gcc-arm-none-eabi, picolibc-arm-none-eabi.
The linker scripts share section placement in bk7231_common.ld. BK7231N
has 192 KiB SRAM plus data and instruction TCM. BK7231T and BK7238 have
256 KiB SRAM. The BK7238 linker places the intc_irq and intc_fiq dispatcher
entries in its 16 KiB ITCM.

This URT-only build does NOT include the Beken SDK -- no Wi-Fi, no BLE,
no SDK-provided UART driver beyond what URT ships. The full OpenWatt
build links against libbeken.a + WiFi/BLE blobs; the URT unittest does
not. The image will boot, run unittests, print results to UART, restart.

Flash
-----

For the XH-WB3S, use the BK7238 build.
The loader checks the BK7238 signature at logical offset 0x100. Add a
CRC16 after each 32 bytes before writing at physical offset 0x11000.
Preserve the bootloader, the download area starting at 0x132000 and
the last 128 KiB containing factory settings. UART1 uses 115200 8N1.

For BK7231N/T, use hid_download_py from the OpenBK7231T_App project:

    git clone https://github.com/openshwprojects/OpenBK7231T_App
    cd OpenBK7231T_App/scripts
    python hid_download.py -d COM5 -f bin/bk7231n_unittest/urt_test.bin \
                           -c bk7231n -a 0x011000

(Use bk7231t / -a 0x011000 for the T variant.)

The bootloader expects the application at offset 0x11000 in flash. Hold
the CEN/RESET button while invoking the tool to enter download mode.

Console
-------

The standalone tests use UART1 at 115200 baud, 8N1. Pins are board-
specific; on most modules UART1 is broken out to a header. The unittest
harness prints results then restarts.

Notes
-----

* ARMv5TE has no atomic instructions. URT's start.S sets the LLVM
  thread-model to "single" so atomics lower to plain loads/stores --
  fine for single-core unittests, NOT safe if you ever bring up
  the SDK's RTOS scheduler alongside URT code.
* Vector table lives in the bootloader (no VTOR on ARM968E-S) -- IRQs
  use the SDK dispatcher in SDK builds. Standalone tests dispatch
  pending ICU lines directly through uRT.
