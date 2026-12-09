    .syntax unified
    .arm
    .section .text.ipq4018_copy, "ax", %progbits
    .balign 4

    /* Picolibc copies unaligned words, which fault on Strongly-ordered DDR. */
    .global memcpy
    .type memcpy, %function
memcpy:
    mov r3, r0
    orr ip, r3, r1
    tst ip, #3
    bne forward_bytes
forward_words:
    cmp r2, #4
    blo forward_bytes
    ldr ip, [r1], #4
    str ip, [r3], #4
    sub r2, r2, #4
    b forward_words
forward_bytes:
    cmp r2, #0
    bxeq lr
    ldrb ip, [r1], #1
    strb ip, [r3], #1
    subs r2, r2, #1
    bne forward_bytes
    bx lr
    .size memcpy, . - memcpy

    .global memmove
    .type memmove, %function
memmove:
    cmp r0, r1
    beq move_done
    blo memcpy
    sub r3, r0, r1
    cmp r3, r2
    bhs memcpy
    add r3, r0, r2
    add r1, r1, r2
    orr ip, r3, r1
    tst ip, #3
    bne backward_bytes
backward_words:
    cmp r2, #4
    blo backward_bytes
    ldr ip, [r1, #-4]!
    str ip, [r3, #-4]!
    sub r2, r2, #4
    b backward_words
backward_bytes:
    cmp r2, #0
    bxeq lr
    ldrb ip, [r1, #-1]!
    strb ip, [r3, #-1]!
    subs r2, r2, #1
    bne backward_bytes
move_done:
    bx lr
    .size memmove, . - memmove

    .global __aeabi_memcpy, __aeabi_memcpy4, __aeabi_memcpy8
    .set __aeabi_memcpy, memcpy
    .set __aeabi_memcpy4, memcpy
    .set __aeabi_memcpy8, memcpy
    .global __aeabi_memmove, __aeabi_memmove4, __aeabi_memmove8
    .set __aeabi_memmove, memmove
    .set __aeabi_memmove4, memmove
    .set __aeabi_memmove8, memmove

    .section .note.GNU-stack, "", %progbits
