    .syntax unified
    .cpu cortex-m33
#ifdef __ARM_FP
    .fpu fpv5-sp-d16
#endif
    .thumb

    /* The bootloader takes its stack and entry from here. The boot ROM's download mode looks for the name at 0x100,
     * which is the vector of interrupts 48 and 49, so the live table is the one in SRAM. */
    .section .boot_table, "a"
    .word   _stack_top, Reset_Handler
    .org    0x100
    .asciz  "BK7236"
    .byte   0

    .section .vector_table, "a"
    .global __vector_table
__vector_table:
    .word   _stack_top, Reset_Handler
    .rept 6
    .word   fault_entry
    .endr
#ifdef URT_FREERTOS
    .word   0, 0, 0, SVCall_Handler, fault_entry, 0, PendSV_Handler, SysTick_Handler
#else
    .word   0, 0, 0, fault_entry, fault_entry, 0, PendSV_Handler, bk7258_systick
#endif
    .rept 64
    .word   _nvic_dispatch
    .endr

    .text
    .global Reset_Handler
    .thumb_func
Reset_Handler:
    cpsid   i
    /* The bootloader leaves a limit for its own stack, and fibre stacks lie below ours. */
    movs    r0, #0
    msr     msplim, r0
    ldr     r0, =_stack_top
    msr     msp, r0
    ldr     r1, =_stack_low
    ldr     r2, =0xa5a5a5a5
1:
    str     r2, [r1], #4
    cmp     r1, r0
    blo     1b

    ldr     r0, =_data_start
    ldr     r1, =_data_end
    ldr     r2, =_data_load
2:
    cmp     r0, r1
    bhs     3f
    ldr     r3, [r2], #4
    str     r3, [r0], #4
    b       2b
3:
    ldr     r0, =_zero_start
    ldr     r1, =_zero_end
    movs    r2, #0
4:
    cmp     r0, r1
    bhs     5f
    str     r2, [r0], #4
    b       4b
5:
    ldr     r0, =0xe000ed00
    ldr     r1, =__vector_table
    str     r1, [r0, #0x08]             /* VTOR */
#ifdef __ARM_FP
    ldr     r1, [r0, #0x88]             /* CPACR */
    orr     r1, r1, #(0xf << 20)
    str     r1, [r0, #0x88]
#endif
    /* Start with no peripheral enables inherited from the bootloader. */
    ldr     r0, =0xe000e180
    mvn     r1, #0
    str     r1, [r0]
    str     r1, [r0, #4]
    dsb
    isb

    bl      bk7258_init
    cpsie   i
    ldr     r4, =__init_array_start
    ldr     r5, =__init_array_end
6:
    cmp     r4, r5
    bhs     7f
    ldr     r0, [r4], #4
    blx     r0
    b       6b
7:
    movs    r0, #0
    movs    r1, #0
    movs    r7, #0
#ifdef URT_FREERTOS
    bl      urt_start_scheduler
#else
    bl      main
#endif
8:
    wfi
    isb
    b       8b

    .thumb_func
fault_entry:
    mrs     r0, ipsr
    tst     lr, #4
    ite     eq
    mrseq   r1, msp
    mrsne   r1, psp
    b       fault_report

    .weak   PendSV_Handler
    .thumb_set PendSV_Handler, fault_entry

    .global __aeabi_read_tp
    .thumb_func
__aeabi_read_tp:
#ifdef URT_FREERTOS
    ldr     r0, =urt_thread_pointer
    ldr     r0, [r0]
#else
    ldr     r0, =_tls_base
#endif
    bx      lr
