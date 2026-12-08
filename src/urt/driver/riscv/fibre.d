module urt.driver.riscv.fibre;

import urt.compiler;
import urt.fibre : coentry_t, cothread_t;
import urt.util : is_aligned;

nothrow @nogc:

version (RISCV64)
{
    // RISC-V 64-bit: callee-saved sp, ra, s0-s11 (14 regs × 8 bytes)
    // With D extension: also fs0-fs11 (12 regs × 8 bytes)
    version (D_HardFloat)
        enum save_state_len = 26; // 14 integer + 12 FP
    else
        enum save_state_len = 14;

    void co_init_stack(void* base, void* top, coentry_t entry)
    {
        assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

        void** p = cast(void**)base;
        p[0] = cast(void*)top;  // starting sp
        p[1] = entry;           // starting ra (entry point)
        p[2] = cast(void*)top;  // starting s0 (frame pointer)
    }

    version (D_HardFloat)
    {
        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                sd sp,    0(a1)
                sd ra,    8(a1)
                sd s0,   16(a1)
                sd s1,   24(a1)
                sd s2,   32(a1)
                sd s3,   40(a1)
                sd s4,   48(a1)
                sd s5,   56(a1)
                sd s6,   64(a1)
                sd s7,   72(a1)
                sd s8,   80(a1)
                sd s9,   88(a1)
                sd s10,  96(a1)
                sd s11, 104(a1)
                fsd fs0,  112(a1)
                fsd fs1,  120(a1)
                fsd fs2,  128(a1)
                fsd fs3,  136(a1)
                fsd fs4,  144(a1)
                fsd fs5,  152(a1)
                fsd fs6,  160(a1)
                fsd fs7,  168(a1)
                fsd fs8,  176(a1)
                fsd fs9,  184(a1)
                fsd fs10, 192(a1)
                fsd fs11, 200(a1)
                ld sp,    0(a0)
                ld s0,   16(a0)
                ld s1,   24(a0)
                ld s2,   32(a0)
                ld s3,   40(a0)
                ld s4,   48(a0)
                ld s5,   56(a0)
                ld s6,   64(a0)
                ld s7,   72(a0)
                ld s8,   80(a0)
                ld s9,   88(a0)
                ld s10,  96(a0)
                ld s11, 104(a0)
                fld fs0,  112(a0)
                fld fs1,  120(a0)
                fld fs2,  128(a0)
                fld fs3,  136(a0)
                fld fs4,  144(a0)
                fld fs5,  152(a0)
                fld fs6,  160(a0)
                fld fs7,  168(a0)
                fld fs8,  176(a0)
                fld fs9,  184(a0)
                fld fs10, 192(a0)
                fld fs11, 200(a0)
                ld ra,    8(a0)
                ret
                `
                : // no outputs
                : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                : "memory";
            }
        }
    }
    else
    {
        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                sd sp,    0(a1)
                sd ra,    8(a1)
                sd s0,   16(a1)
                sd s1,   24(a1)
                sd s2,   32(a1)
                sd s3,   40(a1)
                sd s4,   48(a1)
                sd s5,   56(a1)
                sd s6,   64(a1)
                sd s7,   72(a1)
                sd s8,   80(a1)
                sd s9,   88(a1)
                sd s10,  96(a1)
                sd s11, 104(a1)
                ld sp,    0(a0)
                ld s0,   16(a0)
                ld s1,   24(a0)
                ld s2,   32(a0)
                ld s3,   40(a0)
                ld s4,   48(a0)
                ld s5,   56(a0)
                ld s6,   64(a0)
                ld s7,   72(a0)
                ld s8,   80(a0)
                ld s9,   88(a0)
                ld s10,  96(a0)
                ld s11, 104(a0)
                ld ra,    8(a0)
                ret
                `
                : // no outputs
                : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                : "memory";
            }
        }
    }
}
else version (RISCV32)
{
    version (RISCV32E)
        enum save_state_len = 4;  // RV32E: sp, ra, s0-s1
    else version (D_HardFloat)
        enum save_state_len = 26; // RV32I: 14 integer + 12 FP
    else
        enum save_state_len = 14; // RV32I: sp, ra, s0-s11

    version (RISCV32E)
    {
        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[0] = cast(void*)top;  // starting sp
            p[1] = entry;           // starting ra (entry point)
            p[2] = cast(void*)top;  // starting s0 (frame pointer)
        }

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                sw sp,  0(a1)
                sw ra,  4(a1)
                sw s0,  8(a1)
                sw s1, 12(a1)
                lw sp,  0(a0)
                lw s0,  8(a0)
                lw s1, 12(a0)
                lw ra,  4(a0)
                ret
                `
                : // no outputs
                : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                : "memory";
            }
        }
    }
    else
    {

        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[0] = cast(void*)top;  // starting sp
            p[1] = entry;           // starting ra (entry point)
            p[2] = cast(void*)top;  // starting s0 (frame pointer)
        }

        version (D_HardFloat)
        {
            pragma(inline, false)
            extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
            {
                asm nothrow @nogc
                {
                    `
                    sw sp,   0(a1)
                    sw ra,   4(a1)
                    sw s0,   8(a1)
                    sw s1,  12(a1)
                    sw s2,  16(a1)
                    sw s3,  20(a1)
                    sw s4,  24(a1)
                    sw s5,  28(a1)
                    sw s6,  32(a1)
                    sw s7,  36(a1)
                    sw s8,  40(a1)
                    sw s9,  44(a1)
                    sw s10, 48(a1)
                    sw s11, 52(a1)
                    fsw fs0,  56(a1)
                    fsw fs1,  60(a1)
                    fsw fs2,  64(a1)
                    fsw fs3,  68(a1)
                    fsw fs4,  72(a1)
                    fsw fs5,  76(a1)
                    fsw fs6,  80(a1)
                    fsw fs7,  84(a1)
                    fsw fs8,  88(a1)
                    fsw fs9,  92(a1)
                    fsw fs10, 96(a1)
                    fsw fs11, 100(a1)
                    lw sp,   0(a0)
                    lw s0,   8(a0)
                    lw s1,  12(a0)
                    lw s2,  16(a0)
                    lw s3,  20(a0)
                    lw s4,  24(a0)
                    lw s5,  28(a0)
                    lw s6,  32(a0)
                    lw s7,  36(a0)
                    lw s8,  40(a0)
                    lw s9,  44(a0)
                    lw s10, 48(a0)
                    lw s11, 52(a0)
                    flw fs0,  56(a0)
                    flw fs1,  60(a0)
                    flw fs2,  64(a0)
                    flw fs3,  68(a0)
                    flw fs4,  72(a0)
                    flw fs5,  76(a0)
                    flw fs6,  80(a0)
                    flw fs7,  84(a0)
                    flw fs8,  88(a0)
                    flw fs9,  92(a0)
                    flw fs10, 96(a0)
                    flw fs11, 100(a0)
                    lw ra,   4(a0)
                    ret
                    `
                    : // no outputs
                    : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                    : "memory";
                }
            }
        }
        else
        {
            pragma(inline, false)
            extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
            {
                asm nothrow @nogc
                {
                    `
                    sw sp,   0(a1)
                    sw ra,   4(a1)
                    sw s0,   8(a1)
                    sw s1,  12(a1)
                    sw s2,  16(a1)
                    sw s3,  20(a1)
                    sw s4,  24(a1)
                    sw s5,  28(a1)
                    sw s6,  32(a1)
                    sw s7,  36(a1)
                    sw s8,  40(a1)
                    sw s9,  44(a1)
                    sw s10, 48(a1)
                    sw s11, 52(a1)
                    lw sp,   0(a0)
                    lw s0,   8(a0)
                    lw s1,  12(a0)
                    lw s2,  16(a0)
                    lw s3,  20(a0)
                    lw s4,  24(a0)
                    lw s5,  28(a0)
                    lw s6,  32(a0)
                    lw s7,  36(a0)
                    lw s8,  40(a0)
                    lw s9,  44(a0)
                    lw s10, 48(a0)
                    lw s11, 52(a0)
                    lw ra,   4(a0)
                    ret
                    `
                    : // no outputs
                    : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                    : "memory";
                }
            }
        }
    }
}
