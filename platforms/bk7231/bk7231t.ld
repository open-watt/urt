/*
 * BK7231T (ARM968E-S, ARMv5TE), OTA layout
 *
 * Physical flash partitions:
 *   Bootloader    0x000000, 68 KiB
 *   Application   0x011000, 1156 KiB
 *   OTA           0x132000, 600 KiB
 *   RF firmware   0x1E0000, 4 KiB
 *   NET params    0x1E1000, 4 KiB
 *
 * Runtime SRAM:
 *   0x00400000..0x00400100   vectors and exception register capture
 *   0x00400100..__heap_start  data and BSS
 *   __heap_start..0x0043D800  general heap
 *   0x0043D800..0x0043E000   UND and ABT stacks
 *   0x0043E000..0x00440000   main stack
 *
 * Flash addresses below are logical addresses after controller CRC removal.
 */

MEMORY
{
    /* FLASH includes unpacked RAM-image workspace; _image_limit is the packed boundary. */
    FLASH (rx)  : ORIGIN = 0x00010000, LENGTH = 0x148680
    SRAM  (rwx) : ORIGIN = 0x00400100, LENGTH = 256K - 0x100
}

_image_start = ORIGIN(FLASH);
_image_limit = ORIGIN(FLASH) + 0x108780;

REGION_ALIAS("CODE_RAM", SRAM);
REGION_ALIAS("FAST_RAM", SRAM);
INCLUDE bk7231_common.ld
