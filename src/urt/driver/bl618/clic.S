/* E907 CLIC vectors and IRQ entry, included by the BL618 and BL808 M0 start.S. */

/* Size must match urt.driver.bl618.irq.irq_max. */
    .section .rodata, "a"
    .align 6
    .global __clic_vectors
__clic_vectors:
    .rept 80
    .word _clic_dispatch
    .endr

/* Entered from thread level, where mscratch holds _irq_stack_top. An IRQ nested in a handler that sets MIE
 * lands on the interrupted thread's stack, which mscratch holds meanwhile; the exit masks MIE before it restores mepc. */
#define CLIC_FRAME  160
#define CLIC_MEPC   64
#define CLIC_MCAUSE 68
#define CLIC_FP     72
#define CLIC_FCSR   152

    .section .text, "ax"
    .align  2
    .global _clic_dispatch
    .type   _clic_dispatch, @function
_clic_dispatch:
    csrrw   sp, mscratch, sp
    addi    sp, sp, -CLIC_FRAME
    sw      ra, 0(sp)
    sw      t0, 4(sp)
    sw      t1, 8(sp)
    sw      t2, 12(sp)
    sw      a0, 16(sp)
    sw      a1, 20(sp)
    sw      a2, 24(sp)
    sw      a3, 28(sp)
    sw      a4, 32(sp)
    sw      a5, 36(sp)
    sw      a6, 40(sp)
    sw      a7, 44(sp)
    sw      t3, 48(sp)
    sw      t4, 52(sp)
    sw      t5, 56(sp)
    sw      t6, 60(sp)
    csrr    t0, mepc
    sw      t0, CLIC_MEPC(sp)
    csrr    t0, mcause
    sw      t0, CLIC_MCAUSE(sp)
    fsw     ft0, CLIC_FP+0(sp)
    fsw     ft1, CLIC_FP+4(sp)
    fsw     ft2, CLIC_FP+8(sp)
    fsw     ft3, CLIC_FP+12(sp)
    fsw     ft4, CLIC_FP+16(sp)
    fsw     ft5, CLIC_FP+20(sp)
    fsw     ft6, CLIC_FP+24(sp)
    fsw     ft7, CLIC_FP+28(sp)
    fsw     fa0, CLIC_FP+32(sp)
    fsw     fa1, CLIC_FP+36(sp)
    fsw     fa2, CLIC_FP+40(sp)
    fsw     fa3, CLIC_FP+44(sp)
    fsw     fa4, CLIC_FP+48(sp)
    fsw     fa5, CLIC_FP+52(sp)
    fsw     fa6, CLIC_FP+56(sp)
    fsw     fa7, CLIC_FP+60(sp)
    fsw     ft8, CLIC_FP+64(sp)
    fsw     ft9, CLIC_FP+68(sp)
    fsw     ft10, CLIC_FP+72(sp)
    fsw     ft11, CLIC_FP+76(sp)
    frcsr   t1
    sw      t1, CLIC_FCSR(sp)
    andi    a0, t0, 0x3FF
    call    _irq_dispatch
    csrci   mstatus, 8
    la      t0, clic_irq_tail
    lw      t0, 0(t0)
    beqz    t0, _clic_return
    mv      a0, sp
    jalr    t0

    .global _clic_return
_clic_return:
    lw      t0, CLIC_FCSR(sp)
    fscsr   t0
    flw     ft0, CLIC_FP+0(sp)
    flw     ft1, CLIC_FP+4(sp)
    flw     ft2, CLIC_FP+8(sp)
    flw     ft3, CLIC_FP+12(sp)
    flw     ft4, CLIC_FP+16(sp)
    flw     ft5, CLIC_FP+20(sp)
    flw     ft6, CLIC_FP+24(sp)
    flw     ft7, CLIC_FP+28(sp)
    flw     fa0, CLIC_FP+32(sp)
    flw     fa1, CLIC_FP+36(sp)
    flw     fa2, CLIC_FP+40(sp)
    flw     fa3, CLIC_FP+44(sp)
    flw     fa4, CLIC_FP+48(sp)
    flw     fa5, CLIC_FP+52(sp)
    flw     fa6, CLIC_FP+56(sp)
    flw     fa7, CLIC_FP+60(sp)
    flw     ft8, CLIC_FP+64(sp)
    flw     ft9, CLIC_FP+68(sp)
    flw     ft10, CLIC_FP+72(sp)
    flw     ft11, CLIC_FP+76(sp)
    lw      t0, CLIC_MEPC(sp)
    csrw    mepc, t0
    lw      t0, CLIC_MCAUSE(sp)
    csrw    mcause, t0
    lw      ra, 0(sp)
    lw      t1, 8(sp)
    lw      t2, 12(sp)
    lw      a0, 16(sp)
    lw      a1, 20(sp)
    lw      a2, 24(sp)
    lw      a3, 28(sp)
    lw      a4, 32(sp)
    lw      a5, 36(sp)
    lw      a6, 40(sp)
    lw      a7, 44(sp)
    lw      t3, 48(sp)
    lw      t4, 52(sp)
    lw      t5, 56(sp)
    lw      t6, 60(sp)
    lw      t0, 4(sp)
    addi    sp, sp, CLIC_FRAME
    csrrw   sp, mscratch, sp
    mret
    .size   _clic_dispatch, . - _clic_dispatch

/* The trap vector until start-up has set gp and sp and copied the RAM code a chip reset runs from, and again once a
 * crash is being reported, so it uses none of them: it arms the watchdog and spins until the reset. The watchdog counts
 * the bus clock, which runs while the core does; a loader or earlier firmware may have stopped the 32 kHz one. The
 * timeout is 1 << 23 cycles, 262 ms at 32 MHz and 26 ms at 320 MHz. The timer block may be gated, so it is opened first.
 * CLIC mode needs mtvec.base on 64 bytes. */
#define GLB_CGEN_CFG1   0x20000584

#define WDT_TCCR 0x00
#define WDT_WMER 0x64
#define WDT_WMR  0x68
#define WDT_WSR  0x70
#define WDT_WCR  0x98
#define WDT_WFAR 0x9C
#define WDT_WSAR 0xA0
#define WDT_TCDR 0xBC

.macro  WDT_UNLOCK
    sw      t1, WDT_WFAR(t0)
    sw      t2, WDT_WSAR(t0)
.endm

    .align  6
_crash_reset:
    li      t0, GLB_CGEN_CFG1
    li      t1, 1 << 21                 /* the timer block's clock */
    lw      t2, 0(t0)
    or      t2, t2, t1
    sw      t2, 0(t0)

    li      t0, 0x2000A500
    li      t1, 0xBABA
    li      t2, 0xEB10
    WDT_UNLOCK
    sw      zero, WDT_WMER(t0)
    WDT_UNLOCK
    sw      zero, WDT_WSR(t0)
    lw      t3, WDT_TCCR(t0)
    li      t4, ~(0xF << 8)
    and     t3, t3, t4                  /* the bus clock */
    sw      t3, WDT_TCCR(t0)
    lw      t3, WDT_TCDR(t0)
    li      t4, 0xFF << 24              /* divided by 256 */
    or      t3, t3, t4
    sw      t3, WDT_TCDR(t0)
    WDT_UNLOCK
    li      t3, 0x8000
    sw      t3, WDT_WMR(t0)
    WDT_UNLOCK
    li      t3, 1
    sw      t3, WDT_WCR(t0)
    WDT_UNLOCK
    li      t3, 3                       /* enable, reset on match */
    sw      t3, WDT_WMER(t0)
.Lcrash_wait:
    j       .Lcrash_wait
