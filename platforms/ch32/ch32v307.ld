/* CH32V307 (QingKe V4F RV32IMAFC) layout shared by every code/RAM split; the part file sets MEMORY. */

ENTRY(_start)

EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

SECTIONS
{
    /* Keep hot code near the start of the zero-wait flash mirror. */
    .text : ALIGN(4)
    {
        KEEP(*(.vectors))
        KEEP(*(.text.entry))
        *(.ramfunc .ramfunc.*)
        _critical_end = .;
        *(.text.hot .text.hot.*)
        *(.text._D3urt6driver*)
        *(.text._D3urt*)
        *(.text .text.[!u]*)
        *(.text .text.*)
    } > FLASH

    .rodata : ALIGN(8)
    {
        *(.rodata .rodata.*)
    } > FLASH

    .init_array : ALIGN(4)
    {
        __init_array_start = .;
        KEEP(*(.init_array))
        __init_array_end = .;
    } > FLASH

    /* First in SRAM, so every build finds the reset record at the same address. */
    .reset_record (NOLOAD) : ALIGN(16)
    {
        __reset_record = .;
        . += 16;
    } > SRAM

    /* .data and .tdata are the RAM image: the packer deflates them as one stream. */
    .data : ALIGN(16)
    {
        _data_start = .;
        PROVIDE(__global_pointer$ = . + 0x800);
        *(.sdata .sdata.*)
        *(.srodata .srodata.*)
        *(.got .got.*)
        *(.data .data.*)
        . = ALIGN(8);
        _data_end = .;
    } > SRAM AT > FLASH

    /* The linker counts TLS offsets from an address aligned like the whole segment. */
    .tdata : ALIGN(16)
    {
        _tdata_start = .;
        *(.tdata .tdata.*)
        _tdata_end = .;
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);
    _tdata_load = LOADADDR(.tdata);
    __ram_load_addr = _data_load;
    __ram_data_start__ = _data_start;
    __ram_data_end__ = _data_end;

    _image_start = ORIGIN(FLASH);
    _image_limit = ORIGIN(FLASH) + LENGTH(FLASH);
    _ram_image_load = _data_load;
    _ram_image_start = _data_start;
    _ram_image_end = _tdata_end;
    _flash_end = _tdata_load + SIZEOF(.tdata);

    .tbss (NOLOAD) : ALIGN(4)
    {
        _tbss_start = .;
        *(.tbss .tbss.*)
        _tbss_end = .;
    } > SRAM

    .bss (NOLOAD) : ALIGN(4)
    {
        __bss_start__ = .;
        _bss_start = .;
        *(.sbss .sbss.*)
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

    _stack_size = 10K;

    __heap_start = ALIGN(MAX(_persist_end, _bss_end), 8);
    __heap_end   = ORIGIN(SRAM) + LENGTH(SRAM) - _stack_size;

    _stack_top = ORIGIN(SRAM) + LENGTH(SRAM);
    _stack_low = __heap_end;
    __StackTop = _stack_top;
    ASSERT(__heap_end > __heap_start, "SRAM exhausted: static data collides with the stack")

    /* Bare-metal uRT builds without exceptions and walks the frame-pointer chain, so the unwind
     * tables go here: noeh.ld's INSERT cannot coexist with --enable-non-contiguous-regions. */
    /DISCARD/ :
    {
        *(.eh_frame .eh_frame.* .eh_frame_hdr)
        *(.gcc_except_table .gcc_except_table.*)
        *(.comment)
        *(.note.*)
        *(.gnu.hash)
        *(.gnu.linkonce.*)
    }
}
