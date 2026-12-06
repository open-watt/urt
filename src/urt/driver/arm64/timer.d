module urt.driver.arm64.timer;

nothrow @nogc:

struct GenericTimer
{
    nothrow @nogc:

    static GenericTimer from_cpu()
    {
        ulong el, rate;
        asm nothrow @nogc
        {
            "mrs %0, CurrentEL; mrs %1, cntfrq_el0" : "=r"(el), "=r"(rate);
        }
        return GenericTimer(cast(uint)rate, el == 8);
    }

    uint frequency() const => _frequency;
    bool at_el2() const => _el2;

    ulong read() const
    {
        ulong value;
        if (_el2)
            asm nothrow @nogc { "isb; mrs %0, cntpct_el0" : "=r"(value) :: "memory"; }
        else
            asm nothrow @nogc { "isb; mrs %0, cntvct_el0" : "=r"(value) :: "memory"; }
        return value;
    }

    ulong nanoseconds(ulong count) const
    {
        // Divide the whole seconds first so a long-running counter cannot overflow the product.
        return count / _frequency * nanoseconds_per_second
            + count % _frequency * nanoseconds_per_second / _frequency;
    }

    ulong ticks_at(ulong nanoseconds) const
    {
        immutable seconds = nanoseconds / nanoseconds_per_second;
        immutable fraction = (nanoseconds % nanoseconds_per_second * _frequency
            + nanoseconds_per_second - 1) / nanoseconds_per_second;
        if (seconds > (ulong.max - fraction) / _frequency)
            return ulong.max;
        return seconds * _frequency + fraction;
    }

    void arm(ulong count) const
    {
        immutable ulong enable = 1;
        if (_el2)
            asm nothrow @nogc { "msr cnthp_cval_el2, %0; msr cnthp_ctl_el2, %1; isb" :: "r"(count), "r"(enable) : "memory"; }
        else
            asm nothrow @nogc { "msr cntv_cval_el0, %0; msr cntv_ctl_el0, %1; isb" :: "r"(count), "r"(enable) : "memory"; }
    }

    void disable() const
    {
        if (_el2)
            asm nothrow @nogc { "msr cnthp_ctl_el2, xzr; isb" ::: "memory"; }
        else
            asm nothrow @nogc { "msr cntv_ctl_el0, xzr; isb" ::: "memory"; }
    }

    bool expired() const
    {
        ulong status;
        if (_el2)
            asm nothrow @nogc { "mrs %0, cnthp_ctl_el2" : "=r"(status); }
        else
            asm nothrow @nogc { "mrs %0, cntv_ctl_el0" : "=r"(status); }
        return (status & 5) == 5;
    }

private:

    enum ulong nanoseconds_per_second = 1_000_000_000;

    uint _frequency;
    bool _el2;
}
