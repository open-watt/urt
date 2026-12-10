module urt.driver.qualcomm.timer;

import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_set_priority;

nothrow @nogc:

enum uint mtime_freq_hz = 1_000_000_000;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = true;

extern(C) bool qualcomm_timer_init() => timer_init();

bool timer_init()
{
    _timer = GenericTimer.from_cpu();
    if (!_timer.frequency)
        return false;
    _timer.disable();

    immutable irq = timer_irq_line(_timer.at_el2);
    irq_handler_set(irq, &timer_isr);
    irq_line_set_priority(irq, 0xa0);
    irq_line_enable(irq);
    return true;
}

ulong mtime_read() => _timer.nanoseconds(_timer.read());

void timer_compare_arm(ulong deadline)
{
    if (deadline == ulong.max)
        _timer.disable();
    else
        _timer.arm(_timer.ticks_at(deadline));
}

struct GenericTimer
{
    nothrow @nogc:

    static GenericTimer from_cpu()
    {
        version (AArch64)
        {
            ulong el, rate;
            asm nothrow @nogc { "mrs %0, CurrentEL; mrs %1, cntfrq_el0" : "=r"(el), "=r"(rate); }
            return GenericTimer(cast(uint)rate, el == 8);
        }
        else
        {
            // qcom-ipq4019.dtsi states the timer clock rather than trusting CNTFRQ.
            return GenericTimer(48_000_000, false);
        }
    }

    uint frequency() const => _frequency;
    bool at_el2() const => _el2;

    ulong read() const
    {
        version (AArch64)
        {
            ulong value;
            if (_el2)
                asm nothrow @nogc { "isb; mrs %0, cntpct_el0" : "=r"(value) :: "memory"; }
            else
                asm nothrow @nogc { "isb; mrs %0, cntvct_el0" : "=r"(value) :: "memory"; }
            return value;
        }
        else
        {
            uint low, high;
            asm nothrow @nogc { "isb; mrrc p15, 1, %0, %1, c14" : "=r"(low), "=r"(high) :: "memory"; }
            return (ulong(high) << 32) | low;
        }
    }

    ulong nanoseconds(ulong count) const
    {
        // Divide the whole seconds first so a long-running counter cannot overflow the product.
        return count / _frequency * nanoseconds_per_second + count % _frequency * nanoseconds_per_second / _frequency;
    }

    ulong ticks_at(ulong nanoseconds) const
    {
        immutable seconds = nanoseconds / nanoseconds_per_second;
        immutable fraction = (nanoseconds % nanoseconds_per_second * _frequency + nanoseconds_per_second - 1) / nanoseconds_per_second;
        if (seconds > (ulong.max - fraction) / _frequency)
            return ulong.max;
        return seconds * _frequency + fraction;
    }

    void arm(ulong count) const
    {
        version (AArch64)
        {
            immutable ulong enable = 1;
            if (_el2)
                asm nothrow @nogc { "msr cnthp_cval_el2, %0; msr cnthp_ctl_el2, %1; isb" :: "r"(count), "r"(enable) : "memory"; }
            else
                asm nothrow @nogc { "msr cntv_cval_el0, %0; msr cntv_ctl_el0, %1; isb" :: "r"(count), "r"(enable) : "memory"; }
        }
        else
            asm nothrow @nogc { "mcrr p15, 3, %0, %1, c14; mcr p15, 0, %2, c14, c3, 1; isb" :: "r"(cast(uint)count), "r"(cast(uint)(count >> 32)), "r"(1) : "memory"; }
    }

    void disable() const
    {
        version (AArch64)
        {
            if (_el2)
                asm nothrow @nogc { "msr cnthp_ctl_el2, xzr; isb" ::: "memory"; }
            else
                asm nothrow @nogc { "msr cntv_ctl_el0, xzr; isb" ::: "memory"; }
        }
        else
            asm nothrow @nogc { "mcr p15, 0, %0, c14, c3, 1; isb" :: "r"(0) : "memory"; }
    }

private:

    enum ulong nanoseconds_per_second = 1_000_000_000;

    uint _frequency;
    bool _el2;
}

private:

// The Linux dtsi lists the EL1 virtual and EL2 physical timers on PPIs 4 and 1.
uint timer_irq_line(bool at_el2) => at_el2 ? 16 + 1 : 16 + 4;

__gshared GenericTimer _timer;

void timer_isr(uint)
{
    import urt.driver.timer : timer_compare_fired;

    _timer.disable();
    timer_compare_fired();
}
