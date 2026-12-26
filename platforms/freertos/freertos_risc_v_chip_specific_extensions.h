// E907 CLIC. The port owns offset zero (return PC). Save all 32
// single-precision registers and fcsr even for asynchronous preemption.
#define portasmHAS_MTIME 0
#define portasmADDITIONAL_CONTEXT_SIZE 34

.macro portasmSAVE_ADDITIONAL_REGISTERS
    addi sp, sp, -136
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        fsw f\n, (4 + 4 * \n)(sp)
    .endr
    frcsr t0
    sw t0, 132(sp)
    csrr t0, mcause
    sw t0, 136(sp)
.endm

.macro portasmRESTORE_ADDITIONAL_REGISTERS
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        flw f\n, (4 + 4 * \n)(sp)
    .endr
    lw t0, 132(sp)
    fscsr t0
    lw t0, 136(sp)
    csrw mcause, t0
    addi sp, sp, 136
.endm
