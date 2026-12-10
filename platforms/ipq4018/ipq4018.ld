ENTRY(_start)

PHDRS
{
    ram PT_LOAD FLAGS(7);
    tls PT_TLS;
}

MEMORY
{
    RAM (rwx) : ORIGIN = runtime_base, LENGTH = runtime_ram_size
}

SECTIONS
{
    .text : ALIGN(32) {
        _text_start = .;
        KEEP(*(.text.start))
        *(.text .text.*)
        _text_end = .;
    } > RAM :ram
    .rodata : ALIGN(8) { *(.rodata .rodata.*) } > RAM :ram
    .ARM.extab : ALIGN(4) { *(.ARM.extab*) } > RAM :ram
    .ARM.exidx : ALIGN(4) {
        __exidx_start = .;
        *(.ARM.exidx*)
        __exidx_end = .;
    } > RAM :ram
    .init_array : ALIGN(4) {
        __init_array_start = .;
        KEEP(*(SORT_BY_INIT_PRIORITY(.init_array.*)))
        KEEP(*(.init_array))
        __init_array_end = .;
    } > RAM :ram
    .data : ALIGN(8) { *(.data .data.*) *(.sdata .sdata.*) *(.got .got.*) } > RAM :ram
    .tcb : ALIGN(8) { QUAD(0); } > RAM :ram
    .tdata : ALIGN(8) { *(.tdata .tdata.*) } > RAM :ram :tls
    .tbss (NOLOAD) : ALIGN(8) {
        _tbss_start = .;
        *(.tbss .tbss.*)
        . = ALIGN(4);
        _tbss_end = .;
    } > RAM :ram :tls
    _tls_base = ((SIZEOF(.tdata) ? ADDR(.tdata) : ADDR(.tbss)) - 8) & ~(MAX(ALIGNOF(.tdata), ALIGNOF(.tbss)) - 1);
    .bss (ADDR(.tbss) + SIZEOF(.tbss)) (NOLOAD) : ALIGN(8) {
        _bss_start = .;
        *(.bss .bss.*) *(.sbss .sbss.*) *(COMMON)
        . = ALIGN(4);
        _bss_end = .;
    } :ram
    /* RouterBOOT leaves the page below the runtime alone across a reset or a watchdog bite. */
    .persist (runtime_base - 4K) (NOLOAD) : {
        _persist_start = .;
        *(.persist .persist.*)
        _persist_end = .;
    } :NONE
    __reset_record = runtime_base - 16;
    ASSERT(_persist_end <= __reset_record, "IPQ4018 @persist overflows the page below the runtime")

    __l1 = ALIGN(_bss_end, 16K);
    __heap_start = __l1 + 16K;
    _irq_stack_top = ORIGIN(RAM) + LENGTH(RAM);
    _fault_stack_top = _irq_stack_top - 8K;
    _stack_top = _fault_stack_top - 4K;
    _stack_low = _stack_top - 64K;
    __heap_end = _stack_low;
    __low_ram_start = 0x80000000;
    __low_ram_end = _persist_start;
    ASSERT(__heap_end > __heap_start, "IPQ4018 image exceeds the runtime RAM window")
    __ddr_end = 0x80000000 + ddr_size;
    ASSERT(_irq_stack_top <= __ddr_end, "IPQ4018 runtime RAM window exceeds DDR")

    /DISCARD/ : { *(.note.*) *(.comment) }
}
