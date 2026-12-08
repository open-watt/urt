module urt.driver.ipq6010.timer;

import urt.driver.arm64.timer : GenericTimer;
import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_set_priority;
import urt.driver.ipq6010.irq : timer_irq_line;

nothrow @nogc:

enum uint mtime_freq_hz = 1_000_000_000;
enum bool has_mtime = true;
enum bool has_rtc = false;
enum bool has_mcycle = false;
enum bool has_timer_compare = true;

extern(C) bool ipq6010_timer_init() => timer_init();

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

private:

__gshared GenericTimer _timer;

void timer_isr(uint)
{
    import urt.driver.timer : timer_compare_fired;

    _timer.disable();
    timer_compare_fired();
}
