module urt.driver.ameba.exception;

import urt.internal.exception : Resolved;

nothrow @nogc:

size_t _capture_trace(void*[] addrs) @trusted
{
    assert(false, "TODO: ameba stack trace (libgcc _Unwind_Backtrace over the EHABI tables)");
}

void* _caller_address(uint skip) @trusted
{
    assert(false, "TODO: ameba caller address");
}

// No on-device symbol table; decode offline with addr2line.
bool _resolve_address(void* addr, out Resolved r) @trusted
    => false;

bool _resolve_batch(const(void*)[], Resolved[]) @trusted
    => false;
