    .syntax unified
    .arm

    .section .text.start, "ax", %progbits
    .global _start
    .type _start, %function
_start:
    cpsid aif
    mrs r0, cpsr
    and r0, r0, #0x1f
    cmp r0, #0x1a
    bne svc_entry
    mov r0, #0
    mov r1, #0
    mcrr p15, 4, r0, r1, c14
    mcr p15, 4, r0, c1, c1, 0
    adr r0, svc_entry
    msr elr_hyp, r0
    mov r0, #0xd3
    orr r0, r0, #0x100
    msr spsr_cxsf, r0
    eret
svc_entry:
    cps #0x12
    ldr sp, =_irq_stack_top
    cps #0x13
    ldr sp, =_stack_top
    ldr r0, =vectors
    mcr p15, 0, r0, c12, c0, 0
    /* The bootloader's translation and cache state cannot be trusted for DMA. */
    mrc p15, 0, r0, c1, c0, 0
    bic r0, r0, #0x5
    bic r0, r0, #0x2000
    bic r0, r0, #0x40000000
    mcr p15, 0, r0, c1, c0, 0
    isb
    bl clean_data_cache
    mov r0, #0
    mcr p15, 0, r0, c7, c5, 0
    mcr p15, 0, r0, c7, c5, 6
    dsb sy
    isb

    mov r2, #0
    ldr r0, =_tbss_start
    ldr r1, =_tbss_end
    bl fill_range
    ldr r0, =_bss_start
    ldr r1, =_bss_end
    bl fill_range
    ldr r0, =_stack_low
    mov r1, sp
    ldr r2, =0xa5a5a5a5
    bl fill_range

    bl ipq4018_map_runtime
    bl ipq4018_init
    ldr r4, =__init_array_start
    ldr r5, =__init_array_end
1:
    cmp r4, r5
    bhs 2f
    ldr r0, [r4], #4
    blx r0
    b 1b
2:
    mov r0, #0
    mov r1, #0
    bl main
    b _exit
    .size _start, . - _start

fill_range:
3:
    cmp r0, r1
    strlo r2, [r0], #4
    blo 3b
    bx lr

clean_data_cache:
    mrc p15, 1, r0, c0, c0, 1
    ands r3, r0, #0x07000000
    lsr r3, r3, #23
    beq cache_done
    mov r10, #0
cache_level:
    add r2, r10, r10, lsr #1
    lsr r1, r0, r2
    and r1, r1, #7
    cmp r1, #2
    blt next_level
    mcr p15, 2, r10, c0, c0, 0
    isb
    mrc p15, 1, r1, c0, c0, 0
    and r2, r1, #7
    add r2, r2, #4
    ubfx r4, r1, #3, #10
    clz r5, r4
    ubfx r7, r1, #13, #15
cache_set:
    mov r9, r4
cache_way:
    orr r11, r10, r9, lsl r5
    orr r11, r11, r7, lsl r2
    mcr p15, 0, r11, c7, c14, 2
    subs r9, r9, #1
    bge cache_way
    subs r7, r7, #1
    bge cache_set
next_level:
    add r10, r10, #2
    cmp r3, r10
    bgt cache_level
cache_done:
    mov r10, #0
    mcr p15, 2, r10, c0, c0, 0
    dsb sy
    isb
    bx lr

    .global ipq4018_enable_translation
ipq4018_enable_translation:
    dsb sy
    mov r1, #0
    mcr p15, 0, r1, c2, c0, 2  /* short descriptors, TTBR0 only */
    mcr p15, 0, r0, c2, c0, 0
    mcr p15, 0, r1, c8, c7, 0
    mov r1, #1
    mcr p15, 0, r1, c3, c0, 0  /* domain zero client */
    mrc p15, 0, r0, c1, c0, 1
    orr r0, r0, #0x40         /* Cortex-A7 SMP, cacheable shareable RAM */
    mcr p15, 0, r0, c1, c0, 1
    dsb sy
    isb
    mrc p15, 0, r0, c1, c0, 0
    bic r0, r0, #0x30000000   /* TEX remap and access flag disabled */
    orr r0, r0, #5            /* M and C */
    orr r0, r0, #0x1800       /* I and Z, branch prediction */
    mcr p15, 0, r0, c1, c0, 0
    isb
    bx lr

    /* r0 and r1 cover exclusively owned, whole sections. No code, stack
       or live translation table lies inside the changing mapping. */
    .global dma_set_cacheable
    .type dma_set_cacheable, %function
dma_set_cacheable:
    push {r4-r7, lr}
    add r1, r0, r1
    dsb sy
    cmp r2, #0
    bne 2f
    mov r3, r0
    mrc p15, 0, r4, c0, c0, 1  /* CTR.DminLine */
    ubfx r4, r4, #16, #4
    mov r5, #4
    lsl r4, r5, r4
1:
    mcr p15, 0, r3, c7, c14, 1
    add r3, r3, r4
    cmp r3, r1
    blo 1b
    dsb sy
2:
    ldr r4, =__l1
    mov r5, #0
3:
    add r6, r4, r0, lsr #18
    ldr r7, [r6]
    bic r7, r7, #12
    cmp r2, #0
    orrne r7, r7, #12
    str r5, [r6]
    mcr p15, 0, r6, c7, c10, 1 /* walker may bypass the data cache */
    dsb sy
    mcr p15, 0, r0, c8, c7, 1
    dsb sy
    isb
    str r7, [r6]
    mcr p15, 0, r6, c7, c10, 1
    dsb sy
    isb
    add r0, r0, #0x100000
    cmp r0, r1
    blo 3b
    pop {r4-r7, pc}

    .global __aeabi_read_tp
    .type __aeabi_read_tp, %function
__aeabi_read_tp:
    ldr r0, =_tls_base
    bx lr
    .size __aeabi_read_tp, . - __aeabi_read_tp

    .balign 32
vectors:
    b _start
    b fault
    b fault
    b fault
    b fault
    b fault
    b irq_entry
    b fault

irq_entry:
    sub lr, lr, #4
    push {r0-r3, r12, lr}
    bl qgic2_irq
    pop {r0-r3, r12, lr}
    movs pc, lr

fault:
    cpsid aif
    cps #0x13
    ldr sp, =_fault_stack_top
    b qualcomm_fault

    .ltorg
    .section .note.GNU-stack, "", %progbits
