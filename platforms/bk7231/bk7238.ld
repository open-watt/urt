/* BK7238: the stock 2 MiB loader maps 1088 KiB of logical application
 * flash at 0x10000. Download spans physical 0x132000..0x1DFFFF.
 * SRAM starts with 256 bytes for exception vectors and register capture.
 */
MEMORY
{
    /* FLASH includes unpacked RAM-image workspace; _image_limit is the packed boundary. */
    FLASH (rx)  : ORIGIN = 0x00010000, LENGTH = 0x150000
    ITCM (rwx) : ORIGIN = 0x003F0000, LENGTH = 16K
    SRAM  (rw) : ORIGIN = 0x00400100, LENGTH = 256K - 0x100
}

_image_start = ORIGIN(FLASH);
_image_limit = ORIGIN(FLASH) + 0x10FFA0;

REGION_ALIAS("CODE_RAM", ITCM);
REGION_ALIAS("FAST_RAM", SRAM);
INCLUDE bk7231_common.ld
ASSERT(!DEFINED(__urt_task_tls_capacity) ? 1 : (_tbss_end - _tls_base <= __urt_task_tls_capacity && MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) <= 16), "FreeRTOS TLS capacity")
