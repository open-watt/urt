module urt.driver.x86.fibre;

import urt.compiler;
import urt.fibre : coentry_t, cothread_t;
import urt.util : is_aligned;

nothrow @nogc:

void crash()
{
    assert(false, "Error: returned from fibre!"); // called only if cothread_t entrypoint returns
}

void co_init_stack(void* base, void* top, coentry_t entry)
{
    assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

    void** sp = cast(void**)top;    // seek to top of stack
    *--sp = &crash;                 // crash if entrypoint returns
    *--sp = entry;                  // entry function at return address

    void** p = cast(void**)base;
    p[0] = sp;                      // starting (e/r)sp
    p[1] = null;
}

version (X86_64)
{
    version (Windows)
    {
        // Windows calling convention specifies a bunch of SSE save-regs
        // TODO: we may want a version that omits the SSE stuff if we know SSE is not in use...

        // State: rsp, rbp, rsi, rdi, rbx, r12-r15, [padd], xmm6-xmm15 (16-bytes each)
        enum save_state_len = 30;

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx)
        {
            asm nothrow @nogc
            {
                naked;
                mov [RDX],RSP;
                mov RSP,[RCX];
                pop RAX;
                mov [RDX+ 8],RBP;
                mov [RDX+16],RSI;
                mov [RDX+24],RDI;
                mov [RDX+32],RBX;
                mov [RDX+40],R12;
                mov [RDX+48],R13;
                mov [RDX+56],R14;
                mov [RDX+64],R15;
                movaps [RDX+ 80],XMM6;
                movaps [RDX+ 96],XMM7;
                movaps [RDX+112],XMM8;
                add RDX,112;
                movaps [RDX+ 16],XMM9;
                movaps [RDX+ 32],XMM10;
                movaps [RDX+ 48],XMM11;
                movaps [RDX+ 64],XMM12;
                movaps [RDX+ 80],XMM13;
                movaps [RDX+ 96],XMM14;
                movaps [RDX+112],XMM15;
                mov RBP,[RCX+ 8];
                mov RSI,[RCX+16];
                mov RDI,[RCX+24];
                mov RBX,[RCX+32];
                mov R12,[RCX+40];
                mov R13,[RCX+48];
                mov R14,[RCX+56];
                mov R15,[RCX+64];
                movaps XMM6, [RCX+ 80];
                movaps XMM7, [RCX+ 96];
                movaps XMM8, [RCX+112];
                add RCX,112;
                movaps XMM9, [RCX+ 16];
                movaps XMM10,[RCX+ 32];
                movaps XMM11,[RCX+ 48];
                movaps XMM12,[RCX+ 64];
                movaps XMM13,[RCX+ 80];
                movaps XMM14,[RCX+ 96];
                movaps XMM15,[RCX+112];
                jmp RAX;
            }
        }
    }
    else
    {
        // SystemV has way less save-regs

        // State: rsp, rbp, rbx, r12-r15
        enum save_state_len = 7;

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx)
        {
            asm nothrow @nogc
            {
                naked;
                mov [RSI],RSP;
                mov RSP,[RDI];
                pop RAX;
                mov [RSI+ 8],RBP;
                mov [RSI+16],RBX;
                mov [RSI+24],R12;
                mov [RSI+32],R13;
                mov [RSI+40],R14;
                mov [RSI+48],R15;
                mov RBP,[RDI+ 8];
                mov RBX,[RDI+16];
                mov R12,[RDI+24];
                mov R13,[RDI+32];
                mov R14,[RDI+40];
                mov R15,[RDI+48];
                jmp RAX;
            }
        }
    }
}
else version (X86)
{
    // State: esp, ebp, esi, edi, ebx
    enum save_state_len = 5;

    // x86 cdecl and fastcall are the same for Windows and SystemV
    // DMD doesn't support `fastcall` though
    version (DigitalMars)
    {
        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx)
        {
            asm nothrow @nogc
            {
                naked;
                mov ECX, [ESP + 4]; // load new_ctx (no fastcall)
                mov EDX, [ESP + 8]; // load old_ctx
                mov [EDX], ESP;
                mov ESP, [ECX];
                pop EAX;
                mov [EDX + 4], EBP;
                mov [EDX + 8], ESI;
                mov [EDX + 12], EDI;
                mov [EDX + 16], EBX;
                mov EBP, [ECX + 4];
                mov ESI, [ECX + 8];
                mov EDI, [ECX + 12];
                mov EBX, [ECX + 16];
                jmp EAX;
            }
        }
    }
    else
    {
        pragma(inline, false)
        @callingConvention("fastcc") // `fastcall` calling convention
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                movl %%esp, 0(%%edx)
                movl 0(%%ecx), %%esp
                popl %%eax
                movl %%ebp, 4(%%edx)
                movl %%esi, 8(%%edx)
                movl %%edi, 12(%%edx)
                movl %%ebx, 16(%%edx)
                movl 4(%%ecx), %%ebp
                movl 8(%%ecx), %%esi
                movl 12(%%ecx), %%edi
                movl 16(%%ecx), %%ebx
                jmp *%%eax
                `;
            }
        }
    }
}
