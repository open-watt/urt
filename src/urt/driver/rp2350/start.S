    .syntax unified
#ifdef __ARM_ARCH_6M__
    .cpu    cortex-m0plus
    .thumb
    .section .boot2, "ax"
    .thumb_func
boot2:
    /* Use the ROM's standard 03h XIP setup, then enter the vector table. */
    movs    r2, #0x14
    ldrh    r0, [r2]
    ldrh    r2, [r2, #4]
    ldr     r1, =0x5843
    blx     r2
    blx     r0
    ldr     r0, =0x10000100
    ldr     r1, =0xe000ed08
    str     r0, [r1]
    ldmia   r0!, {r1, r2}
    msr     msp, r1
    bx      r2
    .ltorg
    .org    252
    .word   0 /* filled by boot2_crc.py */
#else
    .cpu    cortex-m33
    .fpu    fpv5-sp-d16
    .thumb

    .section .embedded_block, "a"
    .p2align 2
    .global __embedded_block
__embedded_block:
    .word   0xffffded3              /* PICOBIN_BLOCK_MARKER_START */
    .byte   0x42                    /* ITEM_1BS_IMAGE_TYPE */
    .byte   0x01                    /* one word */
    .hword  0x1021                  /* EXE | SECURITY_S | CPU_ARM | CHIP_RP2350 */
    .byte   0xff                    /* ITEM_2BS_LAST */
    .hword  (__embedded_block_end - __embedded_block - 16) / 4
    .byte   0
    .word   0                       /* single-block loop: next block is this one */
    .word   0xab123579              /* PICOBIN_BLOCK_MARKER_END */
__embedded_block_end:
    .size __embedded_block, . - __embedded_block

#endif
    .section .vector_table, "a"
    .global __vector_table
    .type   __vector_table, %object
__vector_table:
    .word   _stack_top
    .word   Reset_Handler
    .word   NMI_Handler
    .word   HardFault_Handler
    .word   MemManage_Handler
    .word   BusFault_Handler
    .word   UsageFault_Handler
    .word   SecureFault_Handler
    .word   0
    .word   0
    .word   0
    .word   SVCall_Handler
    .word   DebugMon_Handler
    .word   0
    .word   PendSV_Handler
    .word   SysTick_Handler

#ifdef __ARM_ARCH_6M__
    .rept 32
#else
    .rept 52
#endif
    .word   _nvic_dispatch
    .endr

    .size __vector_table, . - __vector_table

    .section .text, "ax"
    .global Reset_Handler
    .type   Reset_Handler, %function
    .thumb_func
Reset_Handler:
#ifdef URT_FREERTOS
    cpsid   i
#endif
    ldr     r0, =_got_start
    ldr     r1, =_got_load
    ldr     r2, =_got_end
    cmp     r0, r1              /* skip if VMA == LMA (not relocated) */
    beq     .Lgot_done
    b       .Lgot_check
.Lgot_copy:
    ldm     r1!, {r3}
    stm     r0!, {r3}
.Lgot_check:
    cmp     r0, r2
    blo     .Lgot_copy
.Lgot_done:

    ldr     r0, =_data_start
    ldr     r1, =_data_load
    ldr     r2, =_data_end
    b       .Ldata_check
.Ldata_copy:
    ldm     r1!, {r3}
    stm     r0!, {r3}
.Ldata_check:
    cmp     r0, r2
    blo     .Ldata_copy

    ldr     r0, =_tdata_start
    ldr     r1, =_tdata_load
    ldr     r2, =_tdata_end
    b       .Ltdata_check
.Ltdata_copy:
    ldm     r1!, {r3}
    stm     r0!, {r3}
.Ltdata_check:
    cmp     r0, r2
    blo     .Ltdata_copy

    ldr     r0, =_stack_low
    mov     r2, sp
    ldr     r3, =0xa5a5a5a5
    b       .Lstack_check
.Lstack_paint:
    stm     r0!, {r3}
.Lstack_check:
    cmp     r0, r2
    blo     .Lstack_paint

    ldr     r0, =_tbss_start
    ldr     r2, =_tbss_end
    movs    r3, #0
    b       .Ltbss_check
.Ltbss_zero:
    stm     r0!, {r3}
.Ltbss_check:
    cmp     r0, r2
    blo     .Ltbss_zero

    ldr     r0, =_bss_start
    ldr     r2, =_bss_end
    movs    r3, #0
    b       .Lbss_check
.Lbss_zero:
    stm     r0!, {r3}
.Lbss_check:
    cmp     r0, r2
    blo     .Lbss_zero

#ifndef __ARM_ARCH_6M__
    ldr     r0, =0xE000ED88     /* CPACR */
    ldr     r1, [r0]
    orr     r1, r1, #(0xF << 20)
    str     r1, [r0]
    dsb
    isb

#endif

#ifdef URT_FREERTOS
    /* The kernel takes its exception stack from VTOR on the first SVC. */
    ldr     r0, =0xE000ED08
    ldr     r1, =__vector_table
    str     r1, [r0]
    dsb
    isb
#endif
    bl      sys_init

    ldr     r4, =__init_array_start
    ldr     r5, =__init_array_end
    b       .Linit_check
.Linit_loop:
    ldr     r0, [r4]
    blx     r0
    adds    r4, r4, #4
.Linit_check:
    cmp     r4, r5
    blo     .Linit_loop

    movs    r0, #0
    movs    r1, #0
    mov     r7, r0
#ifdef URT_FREERTOS
    bl      urt_start_scheduler
#else
    bl      main
#endif

.Lhalt:
    wfi
    b       .Lhalt

    .size Reset_Handler, . - Reset_Handler

    .thumb_func
    .weak   NMI_Handler
    .type   NMI_Handler, %function
NMI_Handler:
    movs    r0, #2
    b       fault_entry

    .thumb_func
    .weak   HardFault_Handler
    .type   HardFault_Handler, %function
HardFault_Handler:
    movs    r0, #3
    b       fault_entry

    .thumb_func
    .weak   MemManage_Handler
    .type   MemManage_Handler, %function
MemManage_Handler:
    movs    r0, #4
    b       fault_entry

    .thumb_func
    .weak   BusFault_Handler
    .type   BusFault_Handler, %function
BusFault_Handler:
    movs    r0, #5
    b       fault_entry

    .thumb_func
    .weak   UsageFault_Handler
    .type   UsageFault_Handler, %function
UsageFault_Handler:
    movs    r0, #6
    b       fault_entry

    .thumb_func
    .weak   SecureFault_Handler
    .type   SecureFault_Handler, %function
SecureFault_Handler:
    movs    r0, #7
    b       fault_entry

/* EXC_RETURN bit 2 says which stack the core pushed the frame on. */
    .thumb_func
    .type   fault_entry, %function
fault_entry:
#ifdef __ARM_ARCH_6M__
    mov     r2, lr
    movs    r1, #4
    tst     r2, r1
    bne     1f
    mrs     r1, msp
    b       2f
1:  mrs     r1, psp
2:  ldr     r2, =fault_report
    bx      r2
#else
    tst     lr, #4
    ite     eq
    mrseq   r1, msp
    mrsne   r1, psp
    b       fault_report
#endif

    .thumb_func
    .weak   SVCall_Handler
    .type   SVCall_Handler, %function
SVCall_Handler:
    b       .

    .thumb_func
    .weak   DebugMon_Handler
    .type   DebugMon_Handler, %function
DebugMon_Handler:
    b       .

    .thumb_func
    .weak   PendSV_Handler
    .type   PendSV_Handler, %function
PendSV_Handler:
    b       .

    .thumb_func
    .weak   SysTick_Handler
    .type   SysTick_Handler, %function
SysTick_Handler:
    b       .

    .thumb_func
    .weak   Default_Handler
    .type   Default_Handler, %function
Default_Handler:
    b       .

    .global __aeabi_read_tp
    .type   __aeabi_read_tp, %function
    .thumb_func
__aeabi_read_tp:
#ifdef URT_FREERTOS
    ldr     r0, =urt_thread_pointer
    ldr     r0, [r0]
#else
    ldr     r0, =_tls_base
#endif
    bx      lr
    .size   __aeabi_read_tp, . - __aeabi_read_tp
