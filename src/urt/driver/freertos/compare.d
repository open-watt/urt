/// Share one hardware compare between the 1 kHz scheduler tick and the uRT alarm.
module urt.driver.freertos.compare;

version (StockFreeRTOS):

mixin template KernelCompare(uint hz, alias read_counter, alias program)
{
@nogc nothrow:
    import urt.driver.irq : irq_critical;
    private __gshared ulong nextTick = ulong.max, alarm = ulong.max;
    private enum period = hz / 1000;
    static assert(hz % 1000 == 0);
    private extern(C) void urt_kernel_tick();

    extern(C) void vPortSetupTimerInterrupt()
    {
        nextTick = read_counter() + period;
        timer_compare_arm(alarm);
    }

    void timer_compare_arm(ulong deadline)
    {
        auto guard = irq_critical();
        alarm = deadline;
        program(deadline < nextTick ? deadline : nextTick);
    }

    void kernel_compare_fired()
    {
        import urt.driver.timer : timer_compare_fired;
        const now = read_counter();
        while (now >= nextTick)
        {
            nextTick += period;
            urt_kernel_tick();
        }
        if (now >= alarm)
        {
            alarm = ulong.max;
            timer_compare_fired();
        }
        timer_compare_arm(alarm);
    }
}
