ENTRY(Reset_Handler)
PROVIDE(EFUSE_LogicalMap_Read = 0x1010ae99);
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

    .data :
    {
        KEEP(*(.image2.entry))
        . = ALIGN(512);
        KEEP(*(.vector_table))
        *(.got .got.* .data .data.* .ramfunc .ramfunc.*)
        . = ALIGN(8);
    } > SRAM AT > FLASH

    .tdata : ALIGN(8)
    {
        *(.tdata .tdata.*)
        . = ALIGN(8);
    } > SRAM AT > FLASH
    _tdata_start = ADDR(.tdata);
    /* Image1 copies the packed RAM segment before entry. Its header shifts the flash bytes. */
    _tdata_load = ADDR(.tdata);
    _tdata_end = ADDR(.tdata) + SIZEOF(.tdata);
    _zero_start = ADDR(.tdata) + SIZEOF(.tdata);
    .tbss (NOLOAD) : { *(.tbss .tbss.*) } > SRAM
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);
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
    ASSERT(__heap_end > __heap_start, "KM4 SRAM exhausted")
    ASSERT((__vector_table & 511) == 0, "KM4 vector alignment")

    /DISCARD/ : { *(.comment .note.* .gnu.hash .gnu.linkonce.*) }
}
