// The RISC-V port owns offset zero (return PC). Save all 32
// single-precision registers and fcsr even for asynchronous preemption.
#define portasmHAS_MTIME 0
#ifdef URT_CH32
#define portasmADDITIONAL_CONTEXT_SIZE 33
#else
// CLIC also uses mcause when returning from interrupts.
#define portasmADDITIONAL_CONTEXT_SIZE 34
#endif

.macro portasmSAVE_ADDITIONAL_REGISTERS
    addi sp, sp, -(4 * portasmADDITIONAL_CONTEXT_SIZE)
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        fsw f\n, (4 + 4 * \n)(sp)
    .endr
    frcsr t0
    sw t0, 132(sp)
#ifndef URT_CH32
    csrr t0, mcause
    sw t0, 136(sp)
#endif
.endm

.macro portasmRESTORE_ADDITIONAL_REGISTERS
    .irp n,0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
        flw f\n, (4 + 4 * \n)(sp)
    .endr
    lw t0, 132(sp)
    fscsr t0
#ifndef URT_CH32
    lw t0, 136(sp)
    csrw mcause, t0
#endif
    addi sp, sp, (4 * portasmADDITIONAL_CONTEXT_SIZE)
.endm
