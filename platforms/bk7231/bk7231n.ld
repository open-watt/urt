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

ENTRY(Reset_Handler)

EXTERN(_write _read _close _lseek _fstat _isatty _exit _kill _getpid)
EXTERN(_Dmodule_ref __errno_location stdout)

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
    } > ITCM AT> FLASH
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

    /* DTCM is outside the BK7231 DMA allocation contract. */
    .dtcm_data (NOLOAD) : ALIGN(8)
    {
        _dtcm_data_start = .;
        *(.dtcm_data .dtcm_data.*)
        . = ALIGN(4);
        _dtcm_data_end = .;
    } > DTCM
    _fast_heap_start = ALIGN(_dtcm_data_end, 8);

    .tdata : ALIGN(4)
    {
        _tdata_start = .;
        *(.tdata .tdata.*)
        _tdata_end = .;
    } > SRAM AT > FLASH

    _tdata_load = LOADADDR(.tdata);
    /* ARM EABI thread pointer precedes the aligned static TLS block. */
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);

    .data : ALIGN(4)
    {
        _data_start = .;
        *(.data .data.*)
        _data_end = .;
    } > SRAM AT > FLASH

    _data_load = LOADADDR(.data);

    _ram_image_load = _tdata_load;
    _ram_image_start = _tdata_start;
    _ram_image_end = _data_end;

    /* Inflate input cannot extend beyond the original final load region. */
    _flash_end = LOADADDR(.data) + SIZEOF(.data);
    __ram_load_addr = _data_load;
    __ram_data_start__ = _data_start;
    __ram_data_end__ = _data_end;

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

    _stack_size       = 8K;
    _abt_stack_size   = 1K;
    _und_stack_size   = 1K;

    _stack_top    = ORIGIN(DTCM) + LENGTH(DTCM);
    _stack_bottom = _stack_top - _stack_size;
    _abt_stack_start = _stack_bottom - _abt_stack_size;
    _und_stack_start = _abt_stack_start - _und_stack_size;

    _fast_heap_end = _und_stack_start;
    ASSERT(_fast_heap_end >= _fast_heap_start, "DTCM data and stacks overlap")

    __heap_start = ALIGN(_persist_end, 8);
    /* The reset record takes the last 16 bytes of SRAM, where no build moves it. */
    __reset_record = ORIGIN(SRAM) + LENGTH(SRAM) - 16;
    __heap_end   = __reset_record;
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
