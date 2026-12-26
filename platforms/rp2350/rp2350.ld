ENTRY(Reset_Handler)

EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

MEMORY
{
    FLASH (rx)  : ORIGIN = 0x10000000, LENGTH = DEFINED(__filesystem_start) ? __filesystem_start : 4M
    SRAM  (rwx) : ORIGIN = 0x20000000, LENGTH = DEFINED(__rp2040) ? 264K : 520K
}

SECTIONS
{
    .boot2 : { KEEP(*(.boot2)) } > FLASH

    ASSERT(SIZEOF(.boot2) == (DEFINED(__rp2040) ? 256 : 0), "RP2040 boot2 must be 256 bytes")

    .vector_table : ALIGN(4)
    {
        KEEP(*(.vector_table))
    } > FLASH

    /* The boot ROM rejects an image whose first 4KB holds no IMAGE_DEF block. */
    .embedded_block : ALIGN(4)
    {
        KEEP(*(.embedded_block))
    } > FLASH

    .text : ALIGN(4)
    {
        *(.text .text.*)
    } > FLASH

    .rodata : ALIGN(8)
    {
        *(.rodata .rodata.*)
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

    .ARM.exidx : ALIGN(4)
    {
        __exidx_start = .;
        *(.ARM.exidx* .gnu.linkonce.armexidx.*)
        __exidx_end = .;
    } > FLASH

    .ARM.extab : ALIGN(4)
    {
        *(.ARM.extab* .gnu.linkonce.armextab.*)
    } > FLASH

    .got : ALIGN(4)
    {
        _got_load  = LOADADDR(.got);
        _got_start = .;
        *(.got .got.*)
        *(.got.plt)
        _got_end = .;
    } > SRAM AT > FLASH

    .data : ALIGN(4)
    {
        _data_start = .;
        *(.data .data.*)
        *(.ramfunc .ramfunc.*)
        _data_end = .;
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);
    __ram_load_addr = _data_load;
    __ram_data_start__ = _data_start;
    __ram_data_end__ = _data_end;

    .tdata : ALIGN(4)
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
        _tbss_end = .;
    } > SRAM

    /* The thread pointer sits 8 bytes (the ARM TCB) below the TLS block, rounded down to the
     * block alignment: lld places each thread-local at tp + 8 + ((block - 8) mod align). */
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);

    ASSERT(!DEFINED(__urt_task_tls_capacity) || (_tbss_end - _tls_base <= __urt_task_tls_capacity && MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) <= 16), "FreeRTOS task TLS overflow")
    .bss (NOLOAD) : ALIGN(4)
    {
        __bss_start__ = .;
        _bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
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

    _stack_size = 32K;
    _stack_low = ORIGIN(SRAM) + LENGTH(SRAM) - _stack_size;

    /* RP2040 reset_usb_boot overwrites SCRATCH0-1. Keep the 16-byte record
     * at a fixed SRAM address below the stack across firmware changes.
     * RP2350 keeps its existing watchdog SCRATCH0-3 layout. */
    __reset_record = DEFINED(__rp2040) ? _stack_low - 16 : 0x400d800c;
    __heap_start = ALIGN(_persist_end, 8);
    __heap_end   = DEFINED(__rp2040) ? __reset_record : _stack_low;

    _stack_top = ORIGIN(SRAM) + LENGTH(SRAM);
    ASSERT(!DEFINED(__filesystem_start) || (__filesystem_end == 4M && __filesystem_start < __filesystem_end && __filesystem_start % 4096 == 0), "Invalid RP flash partition")
    _flash_app_end = ORIGIN(FLASH) + LENGTH(FLASH);
    __StackTop = _stack_top;
    ASSERT(__heap_end > __heap_start, "SRAM exhausted: static data collides with the stack")

    /DISCARD/ :
    {
        *(.comment)
        *(.note.*)
        *(.gnu.hash)
        *(.gnu.linkonce.*)
    }
}
