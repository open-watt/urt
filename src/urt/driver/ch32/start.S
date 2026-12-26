/* CH32V307 (WCH QingKe V4F RV32IMAFC) startup
 *
 * The boot alias maps the code region at 0, where entry 0 of the vector table is the reset jump.
 * mtvec mode 3 makes the PFIC vector through a table of absolute handler addresses: every core
 * exception lands in _trap_exception, every interrupt in _pfic_dispatch on bare metal.
 * FreeRTOS handles machine ECALL (5) and interrupts (12 onward) on its own stack.
 *
 * QingKe custom CSRs:
 *   intsyscr = 0x804   (hardware prologue/epilogue and nesting; both off)
 *   corecfgr = 0xBC0   (pipeline and prediction control)
 */
#define CSR_INTSYSCR 0x804
#define CSR_CORECFGR 0xBC0

    .section .vectors, "ax"
    .global __vectors
    .option push
    .option norvc
    .align 2
__vectors:
    j       _start
#ifdef URT_FREERTOS
    .rept 4
    .word   _trap_exception
    .endr
    .word   freertos_risc_v_exception_handler
    .rept 6
    .word   _trap_exception
    .endr
    .rept 104 - 12
    .word   freertos_risc_v_interrupt_handler
    .endr
#else
    .rept 11
    .word   _trap_exception
    .endr
    .rept 104 - 12
    .word   _pfic_dispatch
    .endr
#endif
    .option pop

    .section .rodata.ram_image, "a"
    .global _ram_image_deflated
    .type   _ram_image_deflated, @object
_ram_image_deflated:
    .byte   0
    .size   _ram_image_deflated, 1

    .section .text.entry, "ax"
    .global _start
    .type   _start, @function
    .align 2
_start:
    csrc    mstatus, 0x0008

    li      t0, 0x1f            /* the vendor's startup value */
    csrw    CSR_CORECFGR, t0
    csrw    CSR_INTSYSCR, zero

    li      t0, (1 << 13)       /* FS = Initial */
    csrs    mstatus, t0

    la      t0, __vectors
    ori     t0, t0, 3
    csrw    mtvec, t0

    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      tp, _tdata_start
    la      sp, _stack_top

    call    ram_init
    beqz    a0, .Lhalt

    la      a0, _tbss_start
    la      a2, _tbss_end
    bgeu    a0, a2, .Ltbss_done
.Ltbss_zero:
    sw      zero, 0(a0)
    addi    a0, a0, 4
    bltu    a0, a2, .Ltbss_zero
.Ltbss_done:

    la      a0, _bss_start
    la      a2, _bss_end
    bgeu    a0, a2, .Lbss_done
.Lbss_zero:
    sw      zero, 0(a0)
    addi    a0, a0, 4
    bltu    a0, a2, .Lbss_zero
.Lbss_done:

    la      a0, _stack_low
    li      t0, 0xa5a5a5a5
    bgeu    a0, sp, .Lstack_done
.Lstack_paint:
    sw      t0, 0(a0)
    addi    a0, a0, 4
    bltu    a0, sp, .Lstack_paint
.Lstack_done:

    call    sys_init

    la      s0, __init_array_start
    la      s1, __init_array_end
    bgeu    s0, s1, .Linit_done
.Linit_loop:
    lw      t0, 0(s0)
    jalr    t0
    addi    s0, s0, 4
    bltu    s0, s1, .Linit_loop
.Linit_done:

    li      a0, 0
    li      a1, 0
    li      s0, 0
    li      ra, 0
#ifdef URT_FREERTOS
    j       urt_start_scheduler
#else
    j       main
#endif

.Lhalt:
    j       .Lhalt

    .size _start, . - _start


/* Interrupts never nest (intsyscr = 0 leaves mstatus.MIE clear in the handler), so the caller-saved
 * integer and float registers are the whole frame. */
    .section .text.entry, "ax"
    .align  2
    .global _pfic_dispatch
    .type   _pfic_dispatch, @function
_pfic_dispatch:
    addi    sp, sp, -160
    sw      ra,   0(sp)
    sw      t0,   4(sp)
    sw      t1,   8(sp)
    sw      t2,  12(sp)
    sw      a0,  16(sp)
    sw      a1,  20(sp)
    sw      a2,  24(sp)
    sw      a3,  28(sp)
    sw      a4,  32(sp)
    sw      a5,  36(sp)
    sw      a6,  40(sp)
    sw      a7,  44(sp)
    sw      t3,  48(sp)
    sw      t4,  52(sp)
    sw      t5,  56(sp)
    sw      t6,  60(sp)
    fsw     ft0,  64(sp)
    fsw     ft1,  68(sp)
    fsw     ft2,  72(sp)
    fsw     ft3,  76(sp)
    fsw     ft4,  80(sp)
    fsw     ft5,  84(sp)
    fsw     ft6,  88(sp)
    fsw     ft7,  92(sp)
    fsw     fa0,  96(sp)
    fsw     fa1, 100(sp)
    fsw     fa2, 104(sp)
    fsw     fa3, 108(sp)
    fsw     fa4, 112(sp)
    fsw     fa5, 116(sp)
    fsw     fa6, 120(sp)
    fsw     fa7, 124(sp)
    fsw     ft8, 128(sp)
    fsw     ft9, 132(sp)
    fsw     ft10,136(sp)
    fsw     ft11,140(sp)
    frcsr   t0
    sw      t0, 144(sp)

    csrr    a0, mcause
    slli    a0, a0, 1
    srli    a0, a0, 1
    call    _irq_dispatch

    lw      t0, 144(sp)
    fscsr   t0
    flw     ft0,  64(sp)
    flw     ft1,  68(sp)
    flw     ft2,  72(sp)
    flw     ft3,  76(sp)
    flw     ft4,  80(sp)
    flw     ft5,  84(sp)
    flw     ft6,  88(sp)
    flw     ft7,  92(sp)
    flw     fa0,  96(sp)
    flw     fa1, 100(sp)
    flw     fa2, 104(sp)
    flw     fa3, 108(sp)
    flw     fa4, 112(sp)
    flw     fa5, 116(sp)
    flw     fa6, 120(sp)
    flw     fa7, 124(sp)
    flw     ft8, 128(sp)
    flw     ft9, 132(sp)
    flw     ft10,136(sp)
    flw     ft11,140(sp)
    lw      ra,   0(sp)
    lw      t0,   4(sp)
    lw      t1,   8(sp)
    lw      t2,  12(sp)
    lw      a0,  16(sp)
    lw      a1,  20(sp)
    lw      a2,  24(sp)
    lw      a3,  28(sp)
    lw      a4,  32(sp)
    lw      a5,  36(sp)
    lw      a6,  40(sp)
    lw      a7,  44(sp)
    lw      t3,  48(sp)
    lw      t4,  52(sp)
    lw      t5,  56(sp)
    lw      t6,  60(sp)
    addi    sp, sp, 160
    mret
    .size   _pfic_dispatch, . - _pfic_dispatch


/* regs[] layout matches urt.driver.riscv.exception._crash_handler. */
    .section .text.entry, "ax"
    .align  2
    .global _trap_exception
    .type   _trap_exception, @function
_trap_exception:
    addi    sp, sp, -128
    sw      ra,   0(sp)
    sw      sp,   4(sp)
    sw      gp,   8(sp)
    sw      tp,  12(sp)
    sw      t0,  16(sp)
    sw      t1,  20(sp)
    sw      t2,  24(sp)
    sw      s0,  28(sp)
    sw      s1,  32(sp)
    sw      a0,  36(sp)
    sw      a1,  40(sp)
    sw      a2,  44(sp)
    sw      a3,  48(sp)
    sw      a4,  52(sp)
    sw      a5,  56(sp)
    sw      a6,  60(sp)
    sw      a7,  64(sp)
    sw      s2,  68(sp)
    sw      s3,  72(sp)
    sw      s4,  76(sp)
    sw      s5,  80(sp)
    sw      s6,  84(sp)
    sw      s7,  88(sp)
    sw      s8,  92(sp)
    sw      s9,  96(sp)
    sw      s10,100(sp)
    sw      s11,104(sp)
    sw      t3, 108(sp)
    sw      t4, 112(sp)
    sw      t5, 116(sp)
    sw      t6, 120(sp)

    addi    t0, sp, 128
    sw      t0,  4(sp)

    mv      a0, sp
    csrr    a1, mcause
    csrr    a2, mepc
    csrr    a3, mtval
    call    _crash_handler
    call    pfic_system_reset

    .size   _trap_exception, . - _trap_exception
