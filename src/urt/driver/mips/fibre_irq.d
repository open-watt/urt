module urt.driver.mips.fibre_irq;

version (MT7621PreemptibleWorker):

import urt.fibre : yield;

extern(C) void mips_worker_yield() nothrow @nogc
{
    yield();
}
