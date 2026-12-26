/* USER bits 7:5 = 001. Reserve the last 4 KiB for the NB183 serial loader. */
MEMORY
{
    FLASH (rx)  : ORIGIN = 0x00000000, LENGTH = 476K
    SRAM  (rwx) : ORIGIN = 0x20000000, LENGTH = 128K
}

INCLUDE ch32v307.ld
