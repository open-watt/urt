    .section .text.ipq6010_runtime_entry, "ax"
    .global ipq6010_runtime_entry
ipq6010_runtime_entry:
    adrp x0, _stack_top
    add x0, x0, :lo12:_stack_top
    mov sp, x0
    adrp x1, _stack_low
    add x1, x1, :lo12:_stack_low
    ldr x2, =0xa5a5a5a5a5a5a5a5
11:
    stp x2, x2, [x1], #16
    cmp x1, x0
    b.lo 11b
    mrs x9, CurrentEL
    bl ipq6010_map_runtime

    adrp x0, __tls_tcb
    add x0, x0, :lo12:__tls_tcb
    msr tpidr_el0, x0
    cmp x9, #4
    b.ne 1f
    mrs x0, cpacr_el1
    orr x0, x0, #0x300000
    msr cpacr_el1, x0
    b 2f
1:
    mrs x0, cptr_el2
    bic x0, x0, #0x400
    msr cptr_el2, x0
2:
    isb
    bl qualcomm_fault_init
    bl irq_init
    bl qualcomm_timer_init
    cbz w0, 3f
    msr daifclr, #2
    mov x0, xzr
    mov x1, xzr
    bl main
3:
    wfe
    b 3b

    .section .text.ipq6010_map_runtime, "ax"
    .global ipq6010_map_runtime

    /* MAIR indices: 0 Device, 1 Normal non-cacheable, 2 Normal write-back. */
ipq6010_map_runtime:
    mrs x9, CurrentEL
    adrp x0, _translation_tables
    add x1, x0, #4096
    orr x2, x1, #3
    str x2, [x0]
    add x2, x2, #4096
    str x2, [x0, #8]
    /* Instruction fetches must never reach MMIO: XN, plus PXN at EL1. */
    mov x2, #0x0040000000000000
    cmp x9, #4
    b.ne 12f
    orr x2, x2, #0x0020000000000000
12:
    adrp x3, _text_start
    adrp x4, _image_end
    add x4, x4, :lo12:_image_end
    sub x4, x4, #1
    // The static runtime contains absolute link-time pointers.
    ldr x15, =runtime_load_address
    sub x15, x3, x15
    ldr x17, =runtime_load_bias
    cbz x15, 8f
    cmp x15, x17
    b.eq 8f
9:
    wfe
    b 9b
8:
    adrp x17, ipq6010_dma_bias
    str w15, [x17, :lo12:ipq6010_dma_bias]
    /* The page below the image holds @persist and the reset record. */
    sub x3, x3, #4096
    lsr x10, x3, #21
    lsr x11, x4, #21
    ldr x8, =__firmware_start
    lsr x18, x8, #21
    add x7, x1, #8192
    mov x5, #0
4:
    mov x16, x5
    add x17, x5, x15, lsr #21
    cmp x17, x10
    b.lo block_target
    cmp x17, x11
    csel x16, x17, x5, ls
block_target:
    lsl x6, x16, #21
    orr x6, x6, #0x400
    orr x6, x6, #1
    cmp x16, x10
    b.lo outside_block
    b.eq split_block
    cmp x16, x11
    b.hi outside_block
    b.eq split_block
    orr x6, x6, #8
    b normal_block
normal_block:
    orr x6, x6, #0x300
    b 5f
outside_block:
    cmp x5, #512
    b.lo device_block
    lsl x13, x5, #21
    ldr x17, =__low_ram_start
    cmp x13, x17
    b.lo excluded_block
    cmp x5, x18
    b.eq split_block
    cmp x13, x8
    b.lo ram_block
    ldr x17, =__firmware_end
    cmp x13, x17
    b.lo excluded_block
ram_block:
    ldr x17, =__heap_end
    cmp x13, x17
    b.hs excluded_block
    orr x6, x6, #8
    b normal_block
device_block:
    orr x6, x6, x2
    b 5f
excluded_block:
    mov x6, xzr
5:
    str x6, [x1, x5, lsl #3]
    add x5, x5, #1
    cmp x5, #1024
    b.ne 4b
    b tables_ready

split_block:
    /* Keep MMIO in either boundary block mapped as Device. */
    mov x12, #0
page_loop:
    lsl x13, x16, #21
    add x13, x13, x12, lsl #12
    orr x14, x13, #0x400
    orr x14, x14, #3
    cmp x13, x3
    b.lo outside_page
    cmp x13, x4
    b.hi outside_page
    orr x14, x14, #8
    orr x14, x14, #0x300
    b store_page
outside_page:
    lsl x13, x5, #21
    add x13, x13, x12, lsl #12
    orr x14, x13, #0x400
    orr x14, x14, #3
    // Only the actual runtime is aliased into the low device window.
    // Adjacent physical DDR pages belong to the cached ordinary heap.
    tbz x13, #30, device_page
    cmp x5, x18
    b.ne ordinary_page
    cmp x13, x8
    b.lo ordinary_page
    mov x14, xzr
    b store_page
device_page:
    orr x14, x14, x2
    b store_page
ordinary_page:
    orr x14, x14, #8
    orr x14, x14, #0x300
store_page:
    str x14, [x7, x12, lsl #3]
    add x12, x12, #1
    cmp x12, #512
    b.ne page_loop
    orr x6, x7, #3
    add x7, x7, #4096
    b 5b

tables_ready:
    ldr x6, =runtime_readonly_block
    cbz x6, 10f
    lsr x7, x6, #21
    ldr x12, =0x0040000000000785
    orr x6, x6, x12
    cmp x9, #4
    b.ne 8f
    orr x6, x6, #0x0020000000000000
8:
    str x6, [x1, x7, lsl #3]
10:
    dsb sy
    mov x1, #0x4400
    movk x1, #0xff, lsl #16
    cmp x9, #4
    b.ne 6f
    msr mair_el1, x1
    /* TTBR0 tables live in inner-shareable write-back DDR. Use the same
       attributes for the walker (SH0=3, ORGN0=IRGN0=1) at either EL. */
    ldr x2, =0x80993519
    msr tcr_el1, x2
    msr ttbr0_el1, x0
    isb
    tlbi vmalle1
    dsb sy
    isb
    mrs x0, sctlr_el1
    bic x0, x0, #0x80000
    orr x0, x0, #1
    orr x0, x0, #4
    orr x0, x0, #0x1000    /* I */
    msr sctlr_el1, x0
    b 7f
6:
    msr mair_el2, x1
    ldr x2, =0x80803519
    msr tcr_el2, x2
    msr ttbr0_el2, x0
    isb
    tlbi alle2
    dsb sy
    isb
    mrs x0, sctlr_el2
    bic x0, x0, #0x80000
    orr x0, x0, #1
    orr x0, x0, #4
    orr x0, x0, #0x1000    /* I */
    msr sctlr_el2, x0
7:
    isb
    ret

    /* The ordinary heap supplies whole aligned 2 MiB blocks. Runtime
       aliases, firmware and snapshot boundary blocks cannot be allocated. */
    .section .text.dma_set_cacheable, "ax"
    .global dma_set_cacheable
dma_set_cacheable:
    add x1, x0, x1
    dsb sy
    cbnz w2, 2f
    mrs x4, ctr_el0
    ubfx x4, x4, #16, #4
    mov x5, #4
    lsl x4, x5, x4
    mov x3, x0
1:
    dc civac, x3
    add x3, x3, x4
    cmp x3, x1
    b.lo 1b
    dsb sy
2:
    adrp x4, _translation_tables
    add x4, x4, #4096
    mrs x5, CurrentEL
3:
    lsr x3, x0, #21
    add x3, x4, x3, lsl #3
    ldr x6, [x3]
    bic x6, x6, #12
    cmp w2, #0
    cinc x7, xzr, ne
    add x6, x6, #4
    add x6, x6, x7, lsl #2
    str xzr, [x3]
    dsb sy
    lsr x7, x0, #12
    cmp x5, #4
    b.ne 4f
    tlbi vaae1, x7
    b 5f
4:
    tlbi vae2, x7
5:
    dsb sy
    isb
    str x6, [x3]
    dsb sy
    isb
    add x0, x0, #0x200000
    cmp x0, x1
    b.lo 3b
    ret

    .section .bss.ipq6010_dma_bias, "aw", %nobits
    .balign 4
    .global ipq6010_dma_bias
ipq6010_dma_bias:
    .space 4

    .section .text._sbrk, "ax"
    .global _sbrk
_sbrk:
    /* uRT owns the heap; newlib must not allocate from it. */
    mov x0, #-1
    ret

    .section .note.GNU-stack,"",%progbits
