module urt.driver.bl618.wifi_trace;

version (BL618WifiTrace):

import core.volatile : volatileLoad, volatileStore;
import urt.attribute : persist;
import urt.driver.bl_common.uart : uart0_hw_puts;
import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.driver.reset : ResetCause, ResetMark, reset_cause, reset_record_take;
import urt.driver.gpio : gpio_output_init, gpio_output_set;
import urt.time : getTime, MonoTime;

nothrow @nogc:

enum TracePhase : ubyte
{
    calibration,
    booting,
    manager_ready,
    ap_started,
    ap_stopped,
    radio_failed,
}

void trace_init()
{
    const previous = volatileLoad(&checkpoint);
    const mark = reset_record_take();
    const crashed = reset_cause() == ResetCause.watchdog || mark == ResetMark.crashed || mark == ResetMark.suspected_oom;
    if (crashed && (previous >> 16) == trace_signature)
    {
        print_word("BL618 stall checkpoint ", previous & 0xffff);
        if (cast(ushort)previous == 3 || cast(ushort)previous == 7)
            print_word("BL618 last timer handler ", volatileLoad(&timer_handler));
        if (cast(ushort)previous == 0x0200)
        {
            print_word("BL618 radio IRQ pending low ", volatileLoad(&irq_pending_low));
            print_word("BL618 radio IRQ pending high ", volatileLoad(&irq_pending_high));
            print_word("BL618 radio IRQ interrupted PC ", volatileLoad(&irq_interrupted_pc));
        }
    }
    trace_checkpoint(1);
    gpio_output_init(state_pin);
    trace_phase(TracePhase.booting);
}

uint trace_checkpoint(ushort phase)
{
    const previous = volatileLoad(&checkpoint);
    volatileStore(&checkpoint, (trace_signature << 16) | phase);
    return previous;
}

void trace_restore(uint previous)
{
    volatileStore(&checkpoint, previous);
}

void trace_timer_handler(const(void)* handler)
{
    volatileStore(&timer_handler, cast(uint)handler);
    trace_checkpoint(7);
}

uint trace_radio_irq()
{
    // The radio ISR reads these two pending words before dispatching its handlers.
    volatileStore(&irq_pending_low, volatileLoad(cast(uint*)0x2491_0000));
    volatileStore(&irq_pending_high, volatileLoad(cast(uint*)0x2491_0004));
    uint pc;
    asm nothrow @nogc { "csrr %0, mepc" : "=r" (pc); }
    volatileStore(&irq_interrupted_pc, pc);
    return trace_checkpoint(0x0200);
}

void trace_phase(TracePhase phase)
{
    current = phase;
    phase_start = MonoTime.init;
    gpio_output_set(state_pin, phase == TracePhase.calibration);
}

void trace_service()
{
    if (current == TracePhase.calibration)
        return;

    MonoTime now = getTime();
    if (!phase_start)
        phase_start = now;
    const elapsed = (now - phase_start).as!"msecs" % 3000;
    const bool lit = elapsed / 320 < cast(ubyte)current && elapsed % 320 < 160;
    gpio_output_set(state_pin, lit);
}

// Flashes for three seconds; the caller then resets.
void trace_exception()
{
    enum half_period_ticks = mtime_freq_hz * 75 / 1000;
    bool lit = true;
    gpio_output_init(state_pin, lit);
    foreach (i; 0 .. 40)
    {
        const start = mtime_read();
        while (mtime_read() - start < half_period_ticks) {}
        lit = !lit;
        gpio_output_set(state_pin, lit);
    }
}

private:

enum uint state_pin = 21;
enum uint trace_signature = 0x6180;
@persist __gshared uint checkpoint;
@persist __gshared uint timer_handler;
@persist __gshared uint irq_pending_low, irq_pending_high, irq_interrupted_pc;

void print_word(const(char)[] label, uint value)
{
    char[12] line = "0x00000000\r\n";
    enum hex = "0123456789abcdef";
    foreach (i; 0 .. 8)
        line[9 - i] = hex[(value >> (i * 4)) & 15];
    uart0_hw_puts(label);
    uart0_hw_puts(line[]);
}
__gshared TracePhase current;
__gshared MonoTime phase_start;
