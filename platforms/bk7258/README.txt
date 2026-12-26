BK7258 and BK7239N (Beken) -- Cortex-M33 class @ 240 MHz
========================================================

URT runs bare metal on both. They share a driver, src/urt/driver/bk7258.

    PLATFORM    Cores                       FPU    SRAM      Tested on       Chip ID
    bk7258      three, URT uses the first   yes    640 KB    NiceMCU WB5E    0x23A40910
    bk7239n     one                         no     512 KB    NiceMCU BW05S   0x25750920

The regulator settings come from Beken's bk_idk, commit c73e6c9f for the BK7258
and tag v2.2.1.25 for the BK7239N. The BK7258's are for revision 0x23A4xxxx. On
any other revision URT prints "unsupported BK7258 revision" and stops before it
changes them.

Build the unittest image
------------------------

From the URT root:

    make PLATFORM=bk7258 CONFIG=unittest       # or PLATFORM=bk7239n

Outputs (in bin/<platform>_unittest/):

    urt_test         ELF with debug symbols
    urt_test.bin     Flash image

Toolchain required: ldc, gcc-arm-none-eabi, picolibc-arm-none-eabi, python3.
Linker scripts: bk7258.ld here, and ../bk7239n/bk7239n.ld.

Flash
-----

URT takes the place of the factory application and keeps the factory
bootloader, which starts whatever is at 0x11000.

    0x000000 to 0x011000    Factory bootloader. Never write it.
    0x011000 to 0x1dc000    Application

Read the whole flash and keep a copy first. Then write urt_test.bin at 0x11000
through UART0 with a Beken serial loader, unchanged: the image already carries
the CRC that the flash controller checks behind every 32 bytes. On the
BK7258 the factory write-protects the lower 4 MB, so the loader has to lift that
and should put it back.

For a filesystem, define __filesystem_start and __filesystem_end at link time
as physical flash offsets, aligned to 4 KiB. The end is exclusive and must fit
the detected flash. Without a valid range URT exposes no filesystem. On the
WB5E the range must start at or above 0x400000. The BW05S has no factory
write protection, so URT enforces a lower bound of 0x1dc000. Reserve the
board's factory settings separately. URT leaves write protection unchanged.

Watchdog
--------

On expiry the NMI handler reports the fault and requests a core reset.
Retained memory survives this reset. If the handler stalls, the hardware
resets the chip and clears retained memory. Both paths report watchdog.

PWM
---

The BK7258 has six timers. Each line group below shares one timer and duty.
A second independent output in the same group needs software PWM.

    P18/P19/P6/P7    P22/P23    P24/P25    P32/P33    P34/P35    P36/P37

P8 and P9 did not produce a waveform on the WB5E, so hardware PWM refuses
them. The BK7239N can route any of its twelve timers to any GPIO.

Console and UARTs
-----------------

The console is UART0, 115200 baud, 8N1.

              BK7258              BK7239N
    UART0     P11=TX, P10=RX      P11=TX, P10=RX
    UART1     P0=TX,  P1=RX       P0=TX,  P1=RX
    UART2     P31=TX, P30=RX      P19=TX, P18=RX
    UART3                         P12=TX, P13=RX

The BK7239N's UART1 to UART3 can use other pins, chosen in UartConfig. On the
tested chip none of them can send through P14, P17 or P21, or receive through
P21, so those are refused, and so are the console's pins and any that another
open UART holds.

A received frame ends once the line has been quiet for 48, 80, 144 or 272 bits.
URT takes the shortest that covers UartConfig.rx_gap, or 272, and
uart_rx_timing() reports it.
