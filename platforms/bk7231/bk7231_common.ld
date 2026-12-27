ENTRY(Reset_Handler)

EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

SECTIONS
{
    /* The bootloader requires the image header at flash origin. */
    .vectors : ALIGN(4)
    {
        KEEP(*(.text.vectors))
        KEEP(*(.text.entry))
    } > FLASH

    /* Flash-control and clock-changing vendor routines must execute from RAM. */
    .itcm.code ALIGN(8) :
    {
        _itcmcode_ram_begin = .;
        *(.itcm .itcm.*)
        *(.text.intc_hdl_entry)
        *(.text.intc_irq)
        *(.text.intc_fiq)
        *(.text.bk_timer_isr)
        *(.text.power_save_wakeup_isr)
        *(.text.fclk_get_tick)
        *(.text.flash_read_sr)
        *(.text.flash_write_sr)
        *(.text.flash_clr_qwfr)
        *(.text.set_flash_protect)
        *(.text.flash_read)
        *(.text.flash_read_data)
        *(.text.flash_set_qe)
        *(.text.flash_set_qwfr)
        *(.text.flash_set_line_mode*)
        *(.text.flash_get_line_mode)
        *(.text.flash_write)
        *(.text.flash_ctrl)
        *(.text.power_save_dtim_wake)
        *(.text.sctrl_fix_dpll_div)
        . = ALIGN(4);
        _itcmcode_ram_end = .;
    } > CODE_RAM AT> FLASH
    _itcmcode_flash_begin = LOADADDR(.itcm.code);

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

    .dtcm_data (NOLOAD) : ALIGN(8)
    {
        _dtcm_data_start = .;
        *(.dtcm_data .dtcm_data.*)
        . = ALIGN(4);
        _dtcm_data_end = .;
    } > FAST_RAM

    .data : ALIGN(4)
    {
        _data_start = .;
        *(.data .data.*)
        _data_end = .;
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);

    /* Startup copies or inflates both sections as one image. Keep any
       padding before aligned TLS identical in flash and in SRAM. */
    .tdata : AT(_data_load + (ADDR(.tdata) - ADDR(.data))) ALIGN(4)
    {
        _tdata_start = .;
        *(.tdata .tdata.*)
        _tdata_end = .;
    } > SRAM

    _tdata_load = ADDR(.tdata);
    /* ARM EABI thread pointer precedes the aligned static TLS block. */
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);

    _ram_image_load = _data_load;
    _ram_image_start = _data_start;
    _ram_image_end = _tdata_end;

    /* End of the unpacked load image. The stored image ends by _image_limit. */
    _flash_end = LOADADDR(.tdata) + SIZEOF(.tdata);
    __ram_load_addr = _data_load;
    __ram_data_start__ = _data_start;
    __ram_data_end__ = _data_end;

    .tbss (NOLOAD) : ALIGN(4)
    {
        _tbss_start = .;
        *(.tbss .tbss.*)
        _tbss_end = .;
    } > SRAM

    /* GNU ld does not advance the normal SRAM cursor for TLS NOBITS.
       Reserve the bootstrap thread's zero-filled TLS before ordinary BSS. */
    _bootstrap_zero_start = _tbss_start;
    .bss ALIGN(_tbss_end, 8) (NOLOAD) :
    {
        __bss_start__ = .;
        _bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
        __bss_end__ = .;
    } > SRAM

    ASSERT(_ram_image_end <= _bootstrap_zero_start && _tbss_end <= _bss_start,
           "bootstrap TLS overlaps the initializer or BSS")

    /* @persist: never zeroed or loaded; prior contents survive a reset. */
    .persist (NOLOAD) : ALIGN(8)
    {
        _persist_start = .;
        *(.persist .persist.*)
        . = ALIGN(8);
        _persist_end = .;
    } > SRAM

    _stack_size       = DEFINED(__test_stack_size) ? __test_stack_size : 8K;
    _abt_stack_size   = 1K;
    _und_stack_size   = 1K;

    /* The reset record takes the last 16 bytes of SRAM, where no build moves it. */
    __reset_record = ORIGIN(SRAM) + LENGTH(SRAM) - 16;
    _stack_top = ORIGIN(FAST_RAM) + LENGTH(FAST_RAM) - (ORIGIN(FAST_RAM) == ORIGIN(SRAM) ? 16 : 0);
    _stack_bottom = _stack_top - _stack_size;
    _abt_stack_start = _stack_bottom - _abt_stack_size;
    _und_stack_start = _abt_stack_start - _und_stack_size;

    __heap_start = ALIGN(_persist_end, 8);
    __heap_end = ORIGIN(FAST_RAM) == ORIGIN(SRAM) ? _und_stack_start : __reset_record;
    ASSERT(__heap_end - __heap_start >= 32K, "static data has squeezed the heap below 32K")
    _stack_low = _stack_bottom;
    __StackTop = _stack_top;

    /DISCARD/ :
    {
        *(.comment)
        *(.note.*)
        *(.gnu.hash)
        *(.gnu.linkonce.*)
    }
}
