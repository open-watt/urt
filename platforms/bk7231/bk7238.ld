/*
 * BK7238 (RV32IMAC), OTA layout
 *
 * Physical flash partitions:
 *   Bootloader    0x000000, 68 KiB
 *   Application   0x011000, 1156 KiB
 *
 * Logical runtime memory:
 *   SRAM   0x00400000..0x00430000   BSS, data, TLS, the TLSF heap and the main stack
 *
 * Flash addresses below are logical addresses after controller CRC removal.
 */

ENTRY(_start)

EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

MEMORY
{
    /* FLASH includes unpacked RAM-image workspace; _image_limit is the packed boundary. */
    FLASH (rx)  : ORIGIN = 0x00010000, LENGTH = 0x1385A0
    SRAM  (rwx) : ORIGIN = 0x00400000, LENGTH = 192K
}

_image_start = ORIGIN(FLASH);
_image_limit = ORIGIN(FLASH) + 0x1086A0;

SECTIONS
{
    .text : ALIGN(4)
    {
        KEEP(*(.text.entry))
        *(.text .text.*)
    } > FLASH

    .rodata : ALIGN(8)
    {
        *(.rodata .rodata.*)
        *(.srodata .srodata.*)
    } > FLASH

    .eh_frame : ALIGN(8)
    {
        __eh_frame_start = .;
        KEEP(*(.eh_frame))
        KEEP(*(.eh_frame_hdr))
    } > FLASH

    .gcc_except_table : ALIGN(4)
    {
        *(.gcc_except_table .gcc_except_table.*)
    } > FLASH

    .init_array : ALIGN(4)
    {
        __init_array_start = .;
        KEEP(*(.init_array))
        __init_array_end = .;
    } > FLASH

    /* Zeroed state sits below the RAM image so .tdata and .tbss stay one contiguous TLS block. */
    .bss (NOLOAD) : ALIGN(8)
    {
        __bss_start__ = .;
        _bss_start = .;
        *(.bss .bss.*)
        *(.sbss .sbss.*)
        *(.dtcm_data .dtcm_data.*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
        __bss_end__ = .;
    } > SRAM

    /* @persist: never zeroed or loaded; prior contents survive a reset. */
    .persist (NOLOAD) : ALIGN(8)
    {
        _persist_start = .;
        *(.persist .persist.*)
        . = ALIGN(8);
        _persist_end = .;
    } > SRAM

    .data : ALIGN(8)
    {
        _data_start = .;
        *(.data .data.*)
        PROVIDE(__global_pointer$ = . + 0x800);
        *(.sdata .sdata.*)
        *(.got .got.*)
        _data_end = .;
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);

    .tdata : ALIGN(8)
    {
        _tdata_start = .;
        *(.tdata .tdata.*)
        _tdata_end = .;
    } > SRAM AT > FLASH

    _tdata_load = LOADADDR(.tdata);

    .tbss (NOLOAD) : ALIGN(4)
    {
        _tbss_start = .;
        *(.tbss .tbss.*)
        . = ALIGN(4);
        _tbss_end = .;
    } > SRAM

    _ram_image_load = _data_load;
    _ram_image_start = _data_start;
    _ram_image_end = _tdata_end;

    /* Inflate input cannot extend beyond the original final load region. */
    _flash_end = LOADADDR(.tdata) + SIZEOF(.tdata);

    /* The reset record takes the last 16 bytes of SRAM, where no build moves it. */
    __reset_record = ORIGIN(SRAM) + LENGTH(SRAM) - 16;
    _stack_top = __reset_record;
    _stack_low = _stack_top - 8K;
    __StackTop = _stack_top;

    __heap_start = ALIGN(_tbss_end, 8);
    __heap_end   = _stack_low;
    ASSERT(__heap_end - __heap_start >= 32K, "static data has squeezed the heap below 32K")

    /DISCARD/ :
    {
        *(.comment)
        *(.note.*)
        *(.gnu.hash)
        *(.gnu.linkonce.*)
    }
}
