// Time in nanoseconds, which the test moves on. Each look takes a microsecond.
module urt.driver.qualcomm.timer;

nothrow @nogc:

__gshared ulong now = 1;

struct GenericTimer
{
    nothrow @nogc:

    static GenericTimer from_cpu() => GenericTimer();

    ulong read() const => now += 1000;
    ulong nanoseconds(ulong count) const => count;
    ulong ticks_at(ulong nanoseconds) const => nanoseconds;
}
