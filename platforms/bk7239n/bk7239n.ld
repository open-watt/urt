ENTRY(Reset_Handler)
/* A board that reserves a filesystem window in flash defines both as physical offsets. */
PROVIDE(__filesystem_start = 0);
PROVIDE(__filesystem_end = 0);
EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

MEMORY
{
    /* The factory bootloader's 1836 KB application slot starts at 0x11000 in flash. Every 32 bytes there carry a
     * CRC-16, which the flash controller checks and hides from the core. */
    FLASH (rx) : ORIGIN = 0x02010000, LENGTH = 1728K
    SRAM (rwx) : ORIGIN = 0x28000000, LENGTH = 510K
    /* Above the stack and the bootloader's 72 KB, so it survives a core reset. */
    PERSIST (rw) : ORIGIN = 0x2807F800, LENGTH = 1K
}

SECTIONS
{
    /* The bootloader enters an application 4 KB into its slot, behind the vendor's settings, which nothing reads here. */
    .boot_table : { FILL(0xffffffff); . += 0x1000; KEEP(*(.boot_table)) } > FLASH
    .text :
    {
        _text_start = .;
        *(.text .text.*)
        _text_end = .;
    } > FLASH
    .rodata : { *(.rodata .rodata.*) } > FLASH
    .eh_frame :
    {
        __eh_frame_start = .;
        KEEP(*(.eh_frame .eh_frame_hdr))
    } > FLASH
    .gcc_except_table : { *(.gcc_except_table .gcc_except_table.*) } > FLASH
    .init_array : ALIGN(4)
    {
        __init_array_start = .;
        KEEP(*(SORT(.init_array.*)))
        KEEP(*(.init_array))
        __init_array_end = .;
    } > FLASH
    .ARM.exidx :
    {
        __exidx_start = .;
        *(.ARM.exidx* .gnu.linkonce.armexidx.*)
        __exidx_end = .;
    } > FLASH
    .ARM.extab : { *(.ARM.extab* .gnu.linkonce.armextab.*) } > FLASH

    .data : ALIGN(512)
    {
        _data_start = .;
        KEEP(*(.vector_table))
        *(.got .got.* .data .data.* .ramfunc .ramfunc.*)
        *(.iram .interrupt .interrupt.* .itcm_sec_code .dtcm_sec_data) /* the radio libraries' fast code and data */
        . = ALIGN(8);
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);
    .tdata : ALIGN(8)
    {
        *(.tdata .tdata.*)
        . = ALIGN(8);
        _data_end = .;
    } > SRAM AT > FLASH
    ASSERT(LOADADDR(.tdata) - _data_load == ADDR(.tdata) - _data_start, ".data and .tdata load as one block")
    _zero_start = ADDR(.tdata) + SIZEOF(.tdata);
    .tbss (NOLOAD) : { *(.tbss .tbss.*) } > SRAM
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);
    _tdata_load = LOADADDR(.tdata);
    _tdata_start = ADDR(.tdata);
    _tdata_end = _zero_start;
    ASSERT(!DEFINED(__urt_task_tls_capacity) || (ADDR(.tbss) + SIZEOF(.tbss) - _tls_base <= __urt_task_tls_capacity && MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) <= 16), "FreeRTOS task TLS overflow")
    .bss ALIGN(MAX(_zero_start, ADDR(.tbss) + SIZEOF(.tbss)), DEFINED(__urt_task_tls_capacity) ? 16 : 1) (NOLOAD) :
    {
        . = ALIGN(8);
        *(.bss .bss.* COMMON)
        . = ALIGN(8);
        _zero_end = .;
    } > SRAM

    /* @persist: never zeroed or loaded; prior contents survive a reset. */
    .persist (NOLOAD) : ALIGN(8)
    {
        _persist_start = .;
        *(.persist .persist.*)
        . = ALIGN(8);
        _persist_end = .;
    } > PERSIST
    __reset_record = ORIGIN(PERSIST) + LENGTH(PERSIST) - 16;
    ASSERT(_persist_end <= __reset_record, "@persist overlaps the reset record")

    __heap_start = _zero_end;
    _stack_top = ORIGIN(SRAM) + LENGTH(SRAM);
    _stack_low = _stack_top - 32K;
    __heap_end = _stack_low;
    ASSERT(__heap_end > __heap_start, "SRAM exhausted")
    ASSERT((__vector_table & 511) == 0, "vector table alignment")

    /DISCARD/ : { *(.comment .note.* .gnu.hash .gnu.linkonce.*) }
}
