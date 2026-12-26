    .syntax unified
    .cpu cortex-m33
    .thumb

    /* Image1 loads this table into SRAM and patches VectorNS[1] before the non-secure handoff. */
    .section .image2.entry, "a"
    .word   Reset_Handler, 0, __vector_table
    .asciz  "RTKWin"
    .byte   0xff
    .hword  0x0100, 1, 0x8195
    .byte   1, 1
    .word   0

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
    .word   0, 0, 0, fault_entry, fault_entry, 0, fault_entry, ameba_systick
#endif
    .rept 64
    .word   _nvic_dispatch
    .endr

    .text
    .global Reset_Handler
    .thumb_func
Reset_Handler:
    cpsid   i
    ldr     r0, =_stack_top
    msr     msp, r0
    ldr     r1, =_stack_low
    ldr     r2, =0xa5a5a5a5
1:
    str     r2, [r1], #4
    cmp     r1, r0
    blo     1b

    ldr     r0, =_zero_start
    ldr     r1, =_zero_end
    movs    r2, #0
2:
    cmp     r0, r1
    bhs     3f
    str     r2, [r0], #4
    b       2b
3:
    /* Start with no peripheral enables inherited from the bootloader. */
    ldr     r0, =0xe000e180
    mvn     r1, #0
    str     r1, [r0]
    str     r1, [r0, #4]
    dsb
    isb
#ifdef URT_FREERTOS
    ldr     r0, =0xe000ed08
    ldr     r1, =__vector_table
    str     r1, [r0]
    dsb
    isb
#else
    cpsie   i
#endif
    ldr     r4, =__init_array_start
    ldr     r5, =__init_array_end
4:
    cmp     r4, r5
    bhs     5f
    ldr     r0, [r4], #4
    blx     r0
    b       4b
5:
    bl      ameba_timer_init
    movs    r0, #0
    movs    r1, #0
    movs    r7, #0
#ifdef URT_FREERTOS
    bl      urt_start_scheduler
#else
    bl      main
#endif
6:
    wfi
    b       6b

    .thumb_func
fault_entry:
    mrs     r0, ipsr
    tst     lr, #4
    ite     eq
    mrseq   r1, msp
    mrsne   r1, psp
    b       fault_report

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
