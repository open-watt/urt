/// RISC-V crash handler, shared by every bare-metal RISC-V part.
///
/// Called from _trap_exception in start.S. Prints exception info, register
/// dump, and stack backtrace to UART0. Requires -frame-pointer=all for
/// reliable backtrace.
///
/// Register width follows size_t: 32-bit on E907 (BL618 / BL808 M0),
/// 64-bit on C906 (BL808 D0). Output goes through urt.driver.uart's uart0_puts.
module urt.driver.riscv.exception;

import urt.driver.baremetal.exception : walk_fp_chain;
import urt.driver.uart;

@nogc nothrow:

// Register the .eh_frame section with the libgcc unwinder so a D throw
// (assertion failure, fibre abort, etc.) can walk the stack. Called from
// sys_init before anything that might raise; without it, the first throw
// loops inside libgcc looking for an unwind table and pegs the CPU.
extern(C) void exception_init()
{
    version (NoExceptions) {} else
        __register_frame_info(&__eh_frame_start, &__eh_frame_object);
}


private:

extern(C) void __register_frame_info(const void*, void*);
extern(C) extern const ubyte __eh_frame_start;
__gshared ubyte[48] __eh_frame_object;  // libgcc unwinder state -- opaque

immutable const(char)*[16] exception_names = [
    "Instruction address misaligned",
    "Instruction access fault",
    "Illegal instruction",
    "Breakpoint",
    "Load address misaligned",
    "Load access fault",
    "Store address misaligned",
    "Store access fault",
    "Environment call from U-mode",
    "Environment call from S-mode",
    "Reserved",
    "Environment call from M-mode",
    "Instruction page fault",
    "Load page fault",
    "Reserved",
    "Store page fault",
];

immutable const(char)*[31] rnames = [
    "ra ", "sp ", "gp ", "tp ",
    "t0 ", "t1 ", "t2 ",
    "s0 ", "s1 ",
    "a0 ", "a1 ", "a2 ", "a3 ",
    "a4 ", "a5 ", "a6 ", "a7 ",
    "s2 ", "s3 ", "s4 ", "s5 ",
    "s6 ", "s7 ", "s8 ", "s9 ",
    "s10", "s11",
    "t3 ", "t4 ", "t5 ", "t6 ",
];

public:

/// regs[] layout matches the save order in _trap_exception (start.S):
///  [0]=ra [1]=sp [2]=gp [3]=tp [4]=t0..[6]=t2
///  [7]=s0/fp [8]=s1 [9]=a0..[16]=a7
///  [17]=s2..[26]=s11 [27]=t3..[30]=t6
extern(C) void _crash_handler(size_t* regs, size_t mcause, size_t mepc, size_t mtval) @nogc nothrow
{
    import urt.driver.reset : reset_record_crash;
    reset_record_crash();

    version (BL618WifiTrace)
    {
        import urt.driver.bl618.wifi_trace : trace_exception;
        trace_exception();
    }
    else
        report_exception(regs, mcause, mepc, mtval);
}

private void report_exception(size_t* regs, size_t mcause, size_t mepc, size_t mtval) @nogc nothrow
{
    print("\n\n*** CRASH ***\nException: ");

    size_t cause = mcause & (size_t.max >> 1);
    if (cause < 16)
        print(exception_names[cause]);
    else
        print("Unknown exception");

    print(" (cause=");
    hex(mcause);
    print(")\n  mepc  = ");
    hex(mepc);
    print("\n  mtval = ");
    hex(mtval);
    version (BL808_D0) {} else
    {
        // The interrupted thread's sp in an IRQ handler, otherwise _irq_stack_top.
        size_t mscratch;
        asm @nogc nothrow { "csrr %0, mscratch" : "=r" (mscratch); }
        print("\n  mscratch = ");
        hex(mscratch);
    }
    print("\n\nRegisters:\n");

    foreach (i; 0 .. 31)
    {
        print("  ");
        print(rnames[i]);
        print(" = ");
        hex(regs[i]);
        if ((i % 4) == 3 || i == 30)
            uart0_putc('\n');
    }

    print("\nBacktrace:\n  [0] ");
    hex(mepc);
    print("  (faulting PC)\n");

    void*[32] addrs = void;
    const n = walk_fp_chain(regs[7], addrs[]); // s0 = frame pointer

    foreach (depth, addr; addrs[0 .. n])
    {
        print("  [");
        const d = depth + 1;
        if (d < 10)
            uart0_putc(cast(char)('0' + d));
        else
        {
            uart0_putc(cast(char)('0' + d / 10));
            uart0_putc(cast(char)('0' + d % 10));
        }
        print("] ");
        hex(cast(size_t) addr);
        uart0_putc('\n');
    }

    print("\n*** HALTED ***\n");
}


private:

void print(const(char)* s)
{
    for (; *s; ++s)
    {
        if (*s == '\n')
            uart0_puts("\r");
        uart0_puts(s[0 .. 1]);
    }
}

void hex(size_t val)
{
    char[2 + size_t.sizeof * 2] buf = void;
    buf[0 .. 2] = "0x";
    size_t n = 2;
    int shift = size_t.sizeof * 8 - 4;
    while (shift > 0 && ((val >> shift) & 0xF) == 0)
        shift -= 4;
    for (; shift >= 0; shift -= 4)
        buf[n++] = "0123456789abcdef"[(val >> shift) & 0xF];
    uart0_puts(buf[0 .. n]);
}
