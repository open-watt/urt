    .option arch, +zicsr

    .section .rodata.ram_image, "a"
    .global _ram_image_deflated
    .type _ram_image_deflated, @object
_ram_image_deflated:
    .byte   0
    .size _ram_image_deflated, 1

    .section .text.entry, "ax"
    .global _start
    .type   _start, @function
    .align  2
_start:
    csrci   mstatus, 0x8
    la      t0, _trap_entry
    csrw    mtvec, t0

    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      tp, _tdata_start
    la      sp, _stack_top

    la      a0, _stack_low
    li      t0, 0xa5a5a5a5
    bgeu    a0, sp, .Lstack_done
.Lstack_paint:
    sw      t0, 0(a0)
    addi    a0, a0, 4
    bltu    a0, sp, .Lstack_paint
.Lstack_done:

    la      t0, _ram_image_deflated
    lbu     t0, 0(t0)
    beqz    t0, .Lram_copy
    li      t1, 1
    bne     t0, t1, .Lhalt
    call    unpack_ram
    beqz    a0, .Lhalt
    j       .Lram_done

.Lram_copy:
    la      a0, _ram_image_start
    la      a1, _ram_image_load
    la      a2, _ram_image_end
    bgeu    a0, a2, .Lram_done
.Lram_copy_words:
    lw      t0, 0(a1)
    sw      t0, 0(a0)
    addi    a0, a0, 4
    addi    a1, a1, 4
    bltu    a0, a2, .Lram_copy_words
.Lram_done:

    la      a0, _bss_start
    la      a2, _bss_end
    bgeu    a0, a2, .Lbss_done
.Lbss_zero:
    sw      zero, 0(a0)
    addi    a0, a0, 4
    bltu    a0, a2, .Lbss_zero
.Lbss_done:

    la      a0, _tbss_start
    la      a2, _tbss_end
    bgeu    a0, a2, .Ltbss_done
.Ltbss_zero:
    sw      zero, 0(a0)
    addi    a0, a0, 4
    bltu    a0, a2, .Ltbss_zero
.Ltbss_done:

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
    call    main

.Lhalt:
    wfi
    j       .Lhalt
    .size _start, . - _start

    /* Frame layout is the regs[] order urt.driver.riscv.exception._crash_handler reads. */
    .section .text, "ax"
    .global _trap_entry
    .type   _trap_entry, @function
    .align  2
_trap_entry:
    addi    sp, sp, -128
    sw      ra,   0(sp)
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
    sw      t0,   4(sp)

    csrr    a1, mcause
    bltz    a1, .Lirq

    la      t0, .Lcrash_spin
    csrw    mtvec, t0
    mv      a0, sp
    csrr    a2, mepc
    csrr    a3, mtval
    call    _crash_handler
    .align  2
.Lcrash_spin:
    wfi
    j       .Lcrash_spin

.Lirq:
    call    intc_irq
    lw      ra,   0(sp)
    lw      t0,  16(sp)
    lw      t1,  20(sp)
    lw      t2,  24(sp)
    lw      a0,  36(sp)
    lw      a1,  40(sp)
    lw      a2,  44(sp)
    lw      a3,  48(sp)
    lw      a4,  52(sp)
    lw      a5,  56(sp)
    lw      a6,  60(sp)
    lw      a7,  64(sp)
    lw      t3, 108(sp)
    lw      t4, 112(sp)
    lw      t5, 116(sp)
    lw      t6, 120(sp)
    addi    sp, sp, 128
    mret
    .size _trap_entry, . - _trap_entry
