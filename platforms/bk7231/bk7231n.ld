/*
 * BK7231N (ARM968E-S, ARMv5TE), OTA layout
 *
 * Physical flash partitions:
 *   Bootloader    0x000000, 68 KiB
 *   Application   0x011000, 1156 KiB
 *   OTA           0x12A000, 664 KiB
 *   RF firmware   0x1D0000, 4 KiB
 *   NET params    0x1D1000, 4 KiB
 *
 * Logical runtime memory:
 *   DTCM   0x003F0000..0x003FEE00   data, TLSF controls, fast heap, UND/ABT/main stacks
 *   ITCM   0x003FEE00..0x00400000   interrupt and flash-control code
 *   SRAM   0x00400000..0x00400100   vectors and exception register capture
 *   SRAM   0x00400100..0x00430000   data, BSS, and the DMA-capable TLSF heap
 *
 * Flash addresses below are logical addresses after controller CRC removal.
 */

MEMORY
{
    /* FLASH includes unpacked RAM-image workspace; _image_limit is the packed boundary. */
    FLASH (rx)  : ORIGIN = 0x00010000, LENGTH = 0x1385A0
    DTCM  (rw)  : ORIGIN = 0x003F0000, LENGTH = 60K - 512
    ITCM  (rwx) : ORIGIN = 0x003FEE00, LENGTH = 4608
    SRAM  (rwx) : ORIGIN = 0x00400100, LENGTH = 192K - 0x100
}

_image_start = ORIGIN(FLASH);
_image_limit = ORIGIN(FLASH) + 0x1086A0;

REGION_ALIAS("CODE_RAM", ITCM);
REGION_ALIAS("FAST_RAM", DTCM);
INCLUDE bk7231_common.ld

_fast_heap_start = ALIGN(_dtcm_data_end, 8);
_fast_heap_end = _und_stack_start;
ASSERT(_fast_heap_end >= _fast_heap_start, "DTCM data and stacks overlap")
