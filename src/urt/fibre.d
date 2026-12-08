module urt.fibre;

import urt.mem;
import urt.time;
import urt.util : is_aligned, max;

version (Windows)
    version = UseWindowsFibreAPI;

debug
{
    enum default_stack_size = 64*1024;
    enum guard_band = 1024;
}
else
{
    enum default_stack_size = 16*1024;
    enum guard_band = 0;
}

nothrow @nogc:


enum YieldResult : ubyte
{
    resumed,
    aborted
}

extern(C++) class AwakenEvent
{
extern(D):
nothrow @nogc:
    abstract bool ready() { return true; }
    void update() {}
}

alias FibreEntryFunc = void function(void*) nothrow @nogc;
alias FibreEntryDelegate = void delegate() nothrow @nogc;
alias ResumeHandler = void delegate() nothrow @nogc;
alias YieldHandler = ResumeHandler function(ref Fibre yielding, AwakenEvent awaken_event) nothrow @nogc;

enum abort_yield_limit = 1000;

struct Fibre
{
nothrow @nogc:

    this() @disable;
    this(ref typeof(this)) @disable;    // disable copy
    this(typeof(this)) @disable;        // disable move

    this(size_t stack_size)
    {
        if (!main_fibre)
            main_fibre = co_active();

        // TODO: i think it's a bug that this stuff isn't initialised!
        is_delegate = false;
        abort_requested = false;
        finished = true; // init in a state ready to be recycled...
        aborted = false;
        abort_yields = 0;

        static void fibre_func() nothrow
        {
            auto this_fibre = cast(Fibre*)co_data();
            while (true)
            {
                if (this_fibre.is_delegate)
                {
                    FibreEntryDelegate dg;
                    dg.ptr = this_fibre.user_data;
                    dg.funcptr = cast(void function() nothrow @nogc)this_fibre.fibre_entry;
                    dg();
                }
                else
                    this_fibre.fibre_entry(this_fibre.user_data);

                this_fibre.finished = true;

                // fibre is finished; we'll just yield immediately anytime it is awakened...
                while (this_fibre.finished)
                    co_switch(main_fibre);

                // fibre was recycled...
            }
        }

        fibre = co_create(stack_size, &fibre_func, &this);
    }

    this(FibreEntryDelegate fibre_entry, YieldHandler yield_handler, size_t stack_size = default_stack_size)
    {
        this(cast(FibreEntryFunc)fibre_entry.funcptr, yield_handler, fibre_entry.ptr, stack_size);

        is_delegate = true;
    }

    this(FibreEntryFunc fibre_entry, YieldHandler yield_handler, void* user_data = null, size_t stack_size = default_stack_size)
    {
        this(stack_size);

        this.fibre_entry = fibre_entry;
        this.yield_handler = yield_handler;
        this.user_data = user_data;

        finished = false;
    }

    package bool valid() const
        => fibre !is null;

    ~this()
    {
        if (fibre is null)
            return;
        assert(co_active() != fibre, "Can't delete the current fibre!");

        if (!finished)
        {
            abort();
            assert(finished && aborted, "Fibre did not abort!");
        }

        co_delete(fibre);
    }

    void resume()
    {
        co_switch(fibre);
    }

    void abort()
    {
        assert(co_active() == main_fibre, "Can't abort the running fibre!");

        if (finished)
            return;

        // every yield in the fibre returns `aborted` from here on, so it falls out through its own error paths
        abort_requested = true;
        aborted = true;
        co_switch(fibre);
        abort_requested = false;

        assert(finished, "Fibre did not return in response to abort!");
    }

    void recycle(FibreEntryDelegate fibre_entry) pure
    {
        assert(is_finished(), "Can't recycle a fibre that hasn't finished yet!");

        this.fibre_entry = cast(FibreEntryFunc)fibre_entry.funcptr;
        user_data = fibre_entry.ptr;
        is_delegate = true;
        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    void recycle(FibreEntryFunc fibre_entry, void* user_data = null) pure
    {
        assert(is_finished(), "Can't recycle a fibre that hasn't finished yet!");

        this.fibre_entry = fibre_entry;
        this.user_data = user_data;
        is_delegate = false;
        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    void reset() pure
    {
        assert(is_finished(), "Can't restart a fibre that hasn't finished yet!");

        abort_requested = false;
        finished = false;
        aborted = false;
        abort_yields = 0;
    }

    bool is_finished() const pure
        => finished;

    bool was_aborted() const pure
        => aborted;

    size_t stack_size() const pure
    {
        assert(fibre, "Fibre not created!");
        auto fdata = co_get_fibre_data(fibre);
        return fdata.stack_size;
    }

    void* user_data;

private:
    FibreEntryFunc fibre_entry;
    YieldHandler yield_handler;

    cothread_t fibre;
    bool is_delegate;
    bool abort_requested;
    bool finished;
    bool aborted;
    ushort abort_yields;
}


YieldResult yield(AwakenEvent ev = null)
{
    debug assert(is_in_fibre(), "Can't yield the main thread!");

    Fibre* this_fibre = &get_fibre();

    // once abort is pending we never suspend again; the fibre must unwind itself and return
    if (this_fibre.abort_requested)
    {
        assert(++this_fibre.abort_yields < abort_yield_limit, "Fibre is ignoring the abort request!");
        return YieldResult.aborted;
    }

    ResumeHandler resume = null;
    if (this_fibre.yield_handler)
        resume = this_fibre.yield_handler(*this_fibre, ev);

    co_switch(main_fibre);

    if (resume)
        resume();

    return this_fibre.abort_requested ? YieldResult.aborted : YieldResult.resumed;
}

YieldResult sleep(Duration dur)
{
    debug assert(is_in_fibre(), "Can't sleep from the main thread!");

    static class SleepEvent : AwakenEvent
    {
    nothrow @nogc:
        import urt.time;

        Timer timer;

        this() @disable;
        this(Duration dur)
        {
            timer = Timer(dur);
        }

        final override bool ready() const
            => timer.expired();
    }

    // record the timer somewhere...
    import urt.util : InPlace;
    auto ev = InPlace!SleepEvent(dur);

    return yield(ev);
}

bool aborting()
    => is_in_fibre() && get_fibre().abort_requested;

ref Fibre get_fibre()
{
    return *cast(Fibre*)co_data();
}

bool is_in_fibre()
{
    // before the first fibre is created main_fibre is null, and co_active() never is
    return main_fibre !is null && co_active() != main_fibre;
}


private:

__gshared void* main_fibre = null;


unittest
{
    // no fibre has necessarily been created yet in a fresh process; is_in_fibre() must say so
    {
        void* saved = main_fibre;
        main_fibre = null;
        assert(!is_in_fibre());
        assert(!aborting());
        main_fibre = saved;
    }

    __gshared x = 0;
    __gshared cleaned_up = false;

    static void entry(void* user_data) nothrow @nogc
    {
        x = 1;
        if (yield() == YieldResult.aborted)
        {
            cleaned_up = true;
            return;
        }
        assert(x == 2);
        x = 3;
        yield();
    }

    static ResumeHandler yield_handler(ref Fibre yielding, AwakenEvent awaken_event) nothrow @nogc
    {
        x += 10;
        return null;
    }

    auto f = Fibre(&entry, &yield_handler);
    f.resume();
    assert(x == 11);
    x = 2;
    f.resume();
    assert(x == 13);
    f.resume();
    assert(f.is_finished);
    assert(!f.was_aborted);
    assert(!cleaned_up);

    f.reset();
    f.resume();
    assert(x == 11);
    f.abort();
    assert(f.is_finished);
    assert(f.was_aborted);
    assert(cleaned_up);

    // a fibre that yields again while unwinding never suspends; it runs straight out
    __gshared uint yields_after_abort = 0;

    static void stubborn(void* user_data) nothrow @nogc
    {
        yield();
        while (yields_after_abort < 4)
        {
            if (yield() == YieldResult.aborted)
                ++yields_after_abort;
        }
    }

    auto g = Fibre(&stubborn, &yield_handler);
    g.resume();
    g.abort();
    assert(g.is_finished && g.was_aborted);
    assert(yields_after_abort == 4);
}


// internal implementations inspired by libco
//-------------------------------------------
nothrow:

package alias cothread_t = void*;
package alias coentry_t = void function() nothrow @nogc;

version (UseWindowsFibreAPI)
    public import urt.driver.windows.fibre;
else version (FreeRTOS)
    public import urt.driver.freertos.fibre;
else
{
    align(16) struct co_fibre_data
    {
        void* user_data;
        uint stack_size;
        uint flags;
    }

    private inout(co_fibre_data)* co_get_fibre_data(inout cothread_t fibre) pure
        => cast(co_fibre_data*)fibre - 1;

    align(16) size_t[save_state_len] co_active_buffer;
    cothread_t co_active_handle = null;

    cothread_t co_active()
    {
        if(!co_active_handle)
            co_active_handle = &co_active_buffer;
        return co_active_handle;
    }

    void* co_data()
        => (cast(co_fibre_data*)co_active_handle - 1).user_data;

    cothread_t co_derive(void[] memory, coentry_t entry, void* data)
    {
        if(!co_active_handle)
            co_active_handle = &co_active_buffer;

        if (!memory.ptr)
            return null;

        co_fibre_data* fdata = cast(co_fibre_data*)memory.ptr;
        fdata.user_data = data;
        fdata.stack_size = cast(uint)(memory.length - co_fibre_data.sizeof);
        fdata.flags = 0;

        cothread_t handle = fdata + 1;
        co_init_stack(handle, memory.ptr + memory.length, entry);
        return handle;
    }

    cothread_t co_create(size_t stack_size, coentry_t entry, void* data)
    {
        if (stack_size < save_state_len * size_t.sizeof + 16 ||
            stack_size > uint.max - co_fibre_data.sizeof - guard_band || (stack_size & 15))
            return null;

        // TODO: (chatgpt suggestions...)

        // On Windows
        //  reserve = VirtualAlloc(NULL, reserve_size, MEM_RESERVE, PAGE_READWRITE)
        //  commit_top = VirtualAlloc(reserve_top - commit_size, commit_size, MEM_COMMIT, PAGE_READWRITE)
        //  mark the page below commit_top with PAGE_GUARD via VirtualProtect
        //
        //  write:
        //    TEB->NtTib.StackBase = reserve_top;
        //    TEB->NtTib.StackLimit = commit_top - commit_size; (or wherever the current low committed limit ends up after guard)
        //    TEB->DeallocationStack = reserve_base;
        //
        //  (x86) TEB->NtTib.ExceptionList = (EXCEPTION_REGISTRATION_RECORD*)-1;
        //  set RSP to StackBase - red_zone - shadow_space (x64), maintain 16-byte alignment
        //  touch a few pages downward to arm the guard

        // On Linux:
        //  mmap(size + page) + mprotect(lowest page, PROT_NONE) instead of guard band
        //
        //  Alignment + call discipline:
        //    On x86-64 SysV: maintain 16-byte RSP alignment at call sites.
        //    Enter the fiber by doing a call into a normal C/C++ function (or an asm thunk with CFI), not a jmp. A call pushes a return address and gives the unwinder a sane CFA.
        //    Provide any ABI-required call scratch (no shadow space on SysV x86-64; AArch64 also needs 16-byte SP alignment).
        //
        //  CFI / unwind info at the top frame:
        //    If your first frame is compiled C/C++, you’re good: GCC/Clang emit DWARF CFI the unwinder can use.
        //    If your first frame is hand-written asm, add .cfi_startproc, .cfi_def_cfa %rsp, 8 (after the call), and proper .cfi_offset/.cfi_def_cfa_offset as you adjust RSP.
        //
        //  Red zone awareness (x86-64 SysV):
        //    The 128-byte red zone exists below RSP. Don’t place your fiber’s SP so close to the guard that normal red-zone use immediately hits the guard. Leave ≥128 B slack above the guard.
        //
        //  Signals (optional but practical).
        //    If your fibers have small stacks, install a signal alt-stack (sigaltstack) so signal handlers don’t blow the fiber stack.
        //    If you intend to throw across a signal frame (rare), ensure handlers are compiled with unwind tables.
        //
        //  Stack overflow behavior.
        //    Linux won’t auto-grow your ad-hoc stack. The guard page gives you a deterministic SIGSEGV instead of silent corruption. Consider pre-touching a page or two to establish mapping.

        // Bare metal:
        //  this code should be fine, check the guard-band from time to time...?

        void[] memory = alloc(stack_size + co_fibre_data.sizeof + guard_band, max(co_fibre_data.alignof, 16), MemFlags.fast);
        if(!memory)
            return null;

        static if (guard_band > 0)
        {
            (cast(uint[])memory[0 .. guard_band/2])[] = 0x0DF0ADBA;
            (cast(uint[])memory[$-guard_band/2 .. $])[] = 0x0DF0ADBA;
            memory = memory[guard_band/2 .. $-guard_band/2];
        }

        cothread_t co = co_derive(memory, entry, data);
        co_fibre_data* fdata = cast(co_fibre_data*)co - 1;
        fdata.flags = 1;
        return co;
    }

    void co_delete(cothread_t handle)
    {
        co_fibre_data* fdata = cast(co_fibre_data*)handle - 1;
        if (fdata.flags & 1)
        {
            void[] memory = (cast(void*)fdata)[0 .. co_fibre_data.sizeof + fdata.stack_size];
            static if (guard_band > 0)
                memory = (memory.ptr - guard_band/2)[0 .. memory.length + guard_band];
            free(memory);
        }
    }

    void co_switch(cothread_t handle)
    {
        cothread_t co_previous_handle = co_active_handle;
        co_active_handle = handle;
        co_swap(co_active_handle, co_previous_handle);
    }


    // platform specific parts...

    import urt.compiler;
    import urt.processor;

    version (X86_64)
        version = Intel;
    else version (X86)
        version = Intel;

    version (Intel)
    {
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
    }
    else version (ARM)
    {
        // State: r4-r11, sp, lr
        enum save_state_len = 10;

        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[8] = cast(void*)top;  // starting sp
            p[9] = entry;           // starting lr
        }

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            // thumb-mode: compiler is generating Thumb instructions (Cortex-M micros)
            // thumb2: ISA supports Thumb-2 (true for both Cortex-M4+ and Cortex-A7+)
            // We check thumb (active mode), not thumb2 (capability), to avoid
            // using the Thumb path on full ARM cores that can use stmia with sp.
            static if (ProcFeatures.thumb && !ProcFeatures.thumb2)
            {
                // Thumb-1 load/store multiple only accepts low registers.
                asm nothrow @nogc
                {
                    `
                    stmia r1!, {r4-r7}
                    mov r2, r8
                    mov r3, r9
                    mov r4, r10
                    mov r5, r11
                    mov r6, sp
                    mov r7, lr
                    stmia r1!, {r2-r7}
                    adds r1, r0, #0
                    adds r1, #16
                    ldmia r1!, {r2-r6}
                    mov r8, r2
                    mov r9, r3
                    mov r10, r4
                    mov r11, r5
                    mov sp, r6
                    ldmia r0!, {r4-r7}
                    ldr r2, [r1]
                    bx r2
                    `
                    : // no outputs
                    : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
                    : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
                }
            }
            else static if (ProcFeatures.thumb)
            {
                // Thumb mode (Cortex-M): SP cannot appear in stm/ldm register lists.
                // Layout: [r4..r11](0-28), [sp](32), [lr/pc](36) - matches co_init_stack
                asm nothrow @nogc
                {
                    `
                    stmia r1!, {r4-r11}
                    mov r2, sp
                    str r2, [r1]
                    str lr, [r1, #4]
                    ldmia r0!, {r4-r11}
                    ldr r2, [r0]
                    ldr r3, [r0, #4]
                    mov sp, r2
                    bx r3
                    `
                    : // no outputs
                    : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
                    : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
                }
            }
            else
            {
                // ARM mode: SP can appear in stm/ldm
                asm nothrow @nogc
                {
                    `
                    stmia r1!, {r4-r11,sp,lr}
                    ldmia r0!, {r4-r11,sp,pc}
                    `
                    : // no outputs
                    : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
                    : "r2", "r3", "r4", "r5", "r6", "r7", "r8", "r9", "r10", "r11", "sp", "lr", "memory";
                }
            }
        }
    }
    else version (AArch64)
    {
        // State: x19-x30 (x29=fp, x30=lr), sp, [padd], v8-v15 (128bits each)
        enum save_state_len = 12 + 1 + 1 + 8*2;

        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[0]  = cast(void*)top; // x16 (stack pointer)
            p[1]  = entry;          // x30 (link register)
            p[12] = cast(void*)top; // x29 (frame pointer)
        }

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                mov x16,sp
                stp x16,x30,[x1]
                ldp x16,x30,[x0]
                mov sp,x16
                stp x19,x20,[x1, 16]
                stp x21,x22,[x1, 32]
                stp x23,x24,[x1, 48]
                stp x25,x26,[x1, 64]
                stp x27,x28,[x1, 80]
                str x29,    [x1, 96]
                stp q8, q9, [x1,112]
                stp q10,q11,[x1,144]
                stp q12,q13,[x1,176]
                stp q14,q15,[x1,208]
                ldp x19,x20,[x0, 16]
                ldp x21,x22,[x0, 32]
                ldp x23,x24,[x0, 48]
                ldp x25,x26,[x0, 64]
                ldp x27,x28,[x0, 80]
                ldr x29,    [x0, 96]
                ldp q8, q9, [x0,112]
                ldp q10,q11,[x0,144]
                ldp q12,q13,[x0,176]
                ldp q14,q15,[x0,208]
                br x30
                `
                : // no outputs
                : // "r"(new_ctx), "r"(old_ctx) // function is @naked, so the ABI takes care of this
                : "x16", "x19", "x20", "x21", "x22", "x23", "x24", "x25", "x26", "x27", "x28", "x29", "x30", "v8", "v9", "v10", "v11", "v12", "v13", "v14", "v15", "memory";
            }
        }
    }
    else version (RISCV64)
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
        // save_state_len must be defined before co_active_buffer (line 444)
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
    else version (Xtensa)
    {
        // Xtensa call0 ABI: callee-saved a0 (return addr), a1 (sp), a12-a15
        // TODO: if windowed ABI is used, need register window spill (entry/retw)
        enum save_state_len = 6;

        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[0] = cast(void*)top;  // starting a1 (sp)
            p[1] = entry;           // starting a0 (return address)
        }

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                s32i a1,  a3, 0
                s32i a0,  a3, 4
                s32i a12, a3, 8
                s32i a13, a3, 12
                s32i a14, a3, 16
                s32i a15, a3, 20
                l32i a1,  a2, 0
                l32i a12, a2, 8
                l32i a13, a2, 12
                l32i a14, a2, 16
                l32i a15, a2, 20
                l32i a0,  a2, 4
                ret
                `
                : // no outputs
                : // a2=new_ctx, a3=old_ctx (@naked, call0 ABI)
                : "memory";
            }
        }
    }
    else version (MIPS32)
    {
        // o32: sp, ra, s0-s7, fp, gp. Soft-float only; hard-float would add f20-f30.
        version (D_HardFloat)
            static assert(false, "TODO: save f20-f30 for hard-float MIPS");
        enum save_state_len = 12;

        void co_init_stack(void* base, void* top, coentry_t entry)
        {
            assert(is_aligned!16(base) && is_aligned!16(top), "Stack must be aligned to 16 bytes");

            void** p = cast(void**)base;
            p[0] = cast(void*)(top - 16);   // starting sp, above it the o32 argument save area
            p[1] = entry;                   // starting ra (entry point)
        }

        pragma(inline, false)
        extern(C) void co_swap(cothread_t new_ctx, cothread_t old_ctx) @naked
        {
            asm nothrow @nogc
            {
                `
                sw $sp,  0($a1)
                sw $ra,  4($a1)
                sw $s0,  8($a1)
                sw $s1, 12($a1)
                sw $s2, 16($a1)
                sw $s3, 20($a1)
                sw $s4, 24($a1)
                sw $s5, 28($a1)
                sw $s6, 32($a1)
                sw $s7, 36($a1)
                sw $fp, 40($a1)
                sw $gp, 44($a1)
                lw $sp,  0($a0)
                lw $s0,  8($a0)
                lw $s1, 12($a0)
                lw $s2, 16($a0)
                lw $s3, 20($a0)
                lw $s4, 24($a0)
                lw $s5, 28($a0)
                lw $s6, 32($a0)
                lw $s7, 36($a0)
                lw $fp, 40($a0)
                lw $gp, 44($a0)
                lw $t9,  4($a0)
                move $ra, $t9
                jr $t9
                `
                : // no outputs
                : // a0=new_ctx, a1=old_ctx (@naked, ABI handles register assignment)
                : "memory";
            }
        }
    }
    else
        static assert(false, "TODO: implement for other architectures!");
}

unittest
{
    __gshared cothread_t main;
    __gshared uint x = 0;

    static void fibre()
    {
        x = cast(uint)cast(size_t)co_data();
        co_switch(main);
        assert(x == 2);
        x = 3;
        co_switch(main);
    }

    main = co_active();
    cothread_t fib = co_create(16*1024, &fibre, cast(void*)1);
    co_switch(fib);
    assert(x == 1);
    x = 2;
    co_switch(fib);
    assert(x == 3);
    co_delete(fib);
}
