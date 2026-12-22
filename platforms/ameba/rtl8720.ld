ENTRY(Reset_Handler)
PROVIDE(EFUSE_LogicalMap_Read = 0x1010ae99);
/* The ROM routine itself, for callers that must not see the WLAN glue's MAC fill-in. */
PROVIDE(rom_EFUSE_LogicalMap_Read = 0x1010ae99);
PROVIDE(FLASH_RxCmd = 0x1010b415);
PROVIDE(FLASH_TxData12B = 0x1010b60d);
PROVIDE(FLASH_Erase = 0x1010b70d);
/* A board that reserves a filesystem window in flash defines both as physical offsets. */
PROVIDE(__filesystem_start = 0);
PROVIDE(__filesystem_end = 0);
PROVIDE(IPC_INTRequest = 0x1010c941);
PROVIDE(BKUP_Set = 0x1010a8d5);
PROVIDE(BOOT_Reason = 0x1010a929);
PROVIDE(CPU_ClkGet = 0x1010e515);
PROVIDE(XTAL_ClkGet = 0x1010e4e9);
PROVIDE(DelayUs = 0x1010a949);
PROVIDE(DelayMs = 0x1010a995);
PROVIDE(p_rom_ssl_ram_map = 0x10001348);
PROVIDE(rom_ssl_ram_map = 0x1000134c);
EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

MEMORY
{
    FLASH (rx) : ORIGIN = 0x0E000020, LENGTH = 2M - 32
    SRAM (rwx) : ORIGIN = 0x10005000, LENGTH = 0x10076C00 - 0x10005000
    /* Above the stack and below the boot ROM's areas, so neither startup nor the bootloader touches it. */
    PERSIST (rw) : ORIGIN = 0x10076C00, LENGTH = 1K
}

SECTIONS
{
    .text :
    {
        _text_start = .;
        *(.text .text.*)
        _text_end = .;
    } > FLASH
    .rodata : { *(.rodata .rodata.* .image2.ram.rodata* .image2.net.ram.rodata*) } > FLASH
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

    .data :
    {
        KEEP(*(.image2.entry))
        . = ALIGN(512);
        KEEP(*(.vector_table))
        *(.got .got.* .data .data.* .ramfunc .ramfunc.*)
        /* Realtek's WLAN driver keeps its interrupt-path code and data in SRAM. */
        *(.image2.ram.text* .image2.net.ram.text* .image2.ram.data* .image2.net.ram.data*)
        . = ALIGN(8);
    } > SRAM AT > FLASH

    .tdata : ALIGN(8)
    {
        *(.tdata .tdata.*)
        . = ALIGN(8);
    } > SRAM AT > FLASH
    _zero_start = ADDR(.tdata) + SIZEOF(.tdata);
    .tbss (NOLOAD) : { *(.tbss .tbss.*) } > SRAM
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);
    .bss MAX(_zero_start, ADDR(.tbss) + SIZEOF(.tbss)) (NOLOAD) :
    {
        . = ALIGN(8);
        /* DMA descriptors and buffers, to be mapped non-cacheable when the data cache is on. The
         * driver ships them as initialised data, but they are all zero. */
        . = ALIGN(32);
        __ram_nocache_start__ = .;
        *(.bdsram.data* .image2.ram.bdsram.data* .image2.net.ram.bdsram.data*)
        . = ALIGN(32);
        __ram_nocache_end__ = .;
        *(.bss .bss.* .image2.ram.bss* .image2.net.ram.bss* COMMON)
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
    ASSERT(__heap_end > __heap_start, "KM4 SRAM exhausted")
    ASSERT((__vector_table & 511) == 0, "KM4 vector alignment")

    /DISCARD/ : { *(.comment .note.* .gnu.hash .gnu.linkonce.*) }
}
