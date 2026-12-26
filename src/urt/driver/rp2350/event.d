// Direct GPIO callbacks and event links share IO_BANK0 on core 0. Each pin has one owner.
module urt.driver.rp2350.event;

import urt.driver.event;
import urt.driver.gpio : GpioInterruptConfig, gpio_interrupt_dispatch;
import urt.driver.rp2350 : unreset_wait, reset_io_bank0, reset_pads_bank0;
import urt.driver.event_core : EventLinks, LinkOwner, gpio_link_check, no_link;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_enable;
import urt.driver.rp2350 : io_bank0_base, mmio_read, mmio_write, pad_input_enable;
import urt.driver.rp2350.gpio : gpio_output_set, num_gpio;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_links = 8;
enum bool has_reflex = false;

bool can_route(EventKind, TaskKind) pure
    => false;

Result link_hw_open(uint slot, EventSource event, Task task, LinkTier minimum, out bool hardware)
{
    hardware = false;
    Result result = gpio_link_check(event, task, minimum, num_gpio);
    if (!result)
        return result;

    // a callback may open or close a link from the ISR
    auto guard = irq_critical();
    if (_links.active(slot))
        return InternalResult.already_exists;
    if (_pin_slot[event.index] != no_link)
        return InternalResult.failed;

    _links.claim(slot, event, task);
    _pin_slot[event.index] = cast(ubyte)slot;

    unreset_wait(reset_io_bank0 | reset_pads_bank0);
    pad_input_enable(event.index);
    immutable uint edges = (event.kind != EventKind.gpio_rising ? edge_low : 0) | (event.kind != EventKind.gpio_falling ? edge_high : 0);
    immutable uint shift = (event.index & 7) * 4;
    mmio_write(io_bank0_base + intr + reg_of(event.index), (edge_low | edge_high) << shift);
    mmio_write(io_bank0_base + proc0_inte + reg_of(event.index) + alias_set, edges << shift);
    irq_handler_set(io_irq_bank0, &bank0_isr);
    irq_line_enable(io_irq_bank0);
    return result;
}

// The NVIC line serves every pin, so it stays enabled; a pin with no enable bits never raises it.
void link_hw_close(uint slot)
{
    auto guard = irq_critical();
    if (!_links.active(slot))
        return;
    immutable uint pin = _links.pin(slot);
    immutable uint shift = (pin & 7) * 4;
    mmio_write(io_bank0_base + proc0_inte + reg_of(pin) + alias_clr, (edge_low | edge_high) << shift);
    mmio_write(io_bank0_base + intr + reg_of(pin), (edge_low | edge_high) << shift);
    _pin_slot[pin] = no_link;
    _links.release(slot);
}


enum uint num_gpio_interrupts = 8;

Result gpio_interrupt_hw_open(uint port, ref const GpioInterruptConfig config)
{
    immutable pin = config.input.line;
    if (config.input.chip || pin >= num_gpio)
        return InternalResult.invalid_parameter;
    auto guard = irq_critical();
    if (_pin_slot[pin] != no_link)
        return InternalResult.already_exists;
    unreset_wait(reset_io_bank0 | reset_pads_bank0);
    pad_input_enable(pin);
    _pin_slot[pin] = cast(ubyte)(num_links + port);
    _ports[port].pin = cast(ubyte)pin;
    // Sample a level already held at attach. The matching edge catches later assertions.
    static immutable ubyte[5] triggers = [edge_high, edge_low, edge_high | edge_low, edge_high | 2, edge_low | 1];
    _ports[port].mask = triggers[config.trigger];
    irq_handler_set(io_irq_bank0, &bank0_isr);
    irq_line_enable(io_irq_bank0);
    return Result.success;
}

void gpio_interrupt_hw_listen(uint port, bool on)
{
    auto guard = irq_critical();
    ref p = _ports[port];
    ++p.generation;
    immutable uint shift = (p.pin & 7) * 4;
    immutable bank = io_bank0_base + reg_of(p.pin);
    mmio_write(bank + proc0_inte + alias_clr, 15u << shift);
    mmio_write(bank + intr, (edge_low | edge_high) << shift);
    if (on)
        mmio_write(bank + proc0_inte + alias_set, uint(p.mask) << shift);
}

void gpio_interrupt_hw_close(uint port, uint pin)
{
    auto guard = irq_critical();
    gpio_interrupt_hw_listen(port, false);
    _pin_slot[pin] = no_link;
}

private:

struct Port
{
    ubyte pin;
    ubyte mask;
    ubyte generation;
}

__gshared Port[num_gpio_interrupts] _ports;

version (RP2040)
{
    enum uint io_irq_bank0 = 13;
    enum uint intr = 0xF0;
    enum uint proc0_inte = 0x100;
    enum uint proc0_ints = 0x120;
}
else
{
    enum uint io_irq_bank0 = 21;
    enum uint intr = 0x230;
    enum uint proc0_inte = 0x248;
    enum uint proc0_ints = 0x278;
}
enum uint alias_set  = 0x2000;
enum uint alias_clr  = 0x3000;
enum uint edge_low   = 1 << 2;
enum uint edge_high  = 1 << 3;

__gshared EventLinks!(num_links, gpio_output_set) _links;
__gshared ubyte[num_gpio] _pin_slot = no_link;

// Eight pins a register, four bits a pin.
uint reg_of(uint pin) pure
    => (pin >> 3) * 4;

void bank0_isr(uint)
{
    import urt.internal.bitop : bsf;

    foreach (r; 0 .. (num_gpio + 7) / 8)
    {
        uint pending;
        LinkOwner[8] owner = void;
        {
            // an edge belongs to the link that owned its pin when it was taken, not to one opened since
            auto guard = irq_critical();
            pending = mmio_read(io_bank0_base + proc0_ints + r * 4);
            // A held level cannot be acknowledged. Mask it before dispatch, leaving edges armed.
            if (pending & 0x3333_3333)
                mmio_write(io_bank0_base + proc0_inte + r * 4 + alias_clr, pending & 0x3333_3333);
            mmio_write(io_bank0_base + intr + r * 4, pending & 0xCCCC_CCCC);
            for (uint p = pending; p; p &= ~(0xFu << bsf(p) / 4 * 4))
            {
                immutable uint i = bsf(p) / 4;
                immutable slot = _pin_slot[r * 8 + i];
                owner[i] = slot < num_links || slot == no_link ? _links.owner(slot) :
                    LinkOwner(slot, _ports[slot - num_links].generation);
            }
        }
        while (pending)
        {
            immutable uint i = bsf(pending) / 4;
            pending &= ~(0xFu << i * 4);
            immutable slot = owner[i].slot;
            if (slot < num_links)
                _links.fire(owner[i]);
            else if (slot != no_link)
            {
                auto guard = irq_critical();
                immutable port = slot - num_links;
                if (owner[i].generation == _ports[port].generation)
                    gpio_interrupt_dispatch(port);
            }
        }
    }
}
