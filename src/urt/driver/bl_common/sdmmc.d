// The SDH block, an SDHCI 3.0 host, on its fixed pads. Data moves on the controller's own DMA (SDMA).
//
// Once the card has answered, a stall is noticed within twice the command's timeout plus twice a block's time on one line,
// whatever the bus width. CMD12 then stops the card, and its response and busy may each take the timeout again. If the
// host will not reset, the transfer completes without CMD12.
module urt.driver.bl_common.sdmmc;

version (BL618):

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bl_common.gpio : gpio_input_init, gpio_input_read, gpio_release, gpio_set_function;
import urt.driver.gpio : Pull;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.sdmmc : SdmmcBusWidth, SdmmcCallbackContext, SdmmcCardChange, SdmmcCardDetect, SdmmcCommand, SdmmcError, SdmmcHost,
    SdmmcHostConfig, SdmmcOperation, SdmmcResponse, sdmmc_complete;
import urt.driver.timer : TimerRequest, mtime_read, oneshot_set, timer_cancel;
import urt.result : InternalResult, Result;
import urt.time : Duration, msecs, usecs;

nothrow @nogc:


enum uint num_sdmmc = 1;
enum size_t sdmmc_buffer_alignment = 32;
enum ubyte sdmmc_card_sense_gpio = 14;

uint sdmmc_count() => num_sdmmc;

bool sdmmc_hw_open(ref SdmmcHost host, uint port, ref const SdmmcHostConfig config)
{
    if (_wired || config.bus_width > SdmmcBusWidth.four || !pin_ok(config.clk_gpio, pin_clk) || !pin_ok(config.cmd_gpio, pin_cmd))
        return false;
    foreach (i; 0 .. config.bus_width)
    {
        if (!pin_ok(config.data_gpio[i], pin_data[i]))
            return false;
    }
    // The boot ROM starts the Wi-Fi PLL that the CPU also runs from.
    if (!(read(wifi_pll_power) & wifi_pll_on))
        return false;

    write(wifi_pll_outputs, read(wifi_pll_outputs) | wifi_pll_96m);
    write(clock_gate, read(clock_gate) | clock_gate_sdh);
    write(kernel_clock, read(kernel_clock) & ~(kernel_clock_enable | kernel_clock_source));
    write(kernel_clock, read(kernel_clock) | kernel_clock_enable);

    if (!start_host(config.frequency))
    {
        stop_host();
        return false;
    }

    _t.phase = Phase.idle;
    _wired = config.bus_width;
    gpio_set_function(pin_clk, sdh_function);
    gpio_set_function(pin_cmd, sdh_function, Pull.up);
    foreach (i; 0 .. _wired)
        gpio_set_function(pin_data[i], sdh_function, Pull.up);

    irq_handler_set(sdh_irq, &sdh_isr);
    irq_line_enable(sdh_irq);

    if (config.cd_gpio == sdmmc_card_sense_gpio)
    {
        _on_card_change = config.on_card_change;
        _card = _sampled = SdmmcCardDetect.unknown;
        sample_card(null);
    }
    return true;
}

void sdmmc_hw_close(ref SdmmcHost host)
{
    timer_cancel(_sample_timer);
    if (_t.phase != Phase.dead)
        stop_host();
    irq_handler_set(sdh_irq, null);
    gpio_release(pin_clk);
    gpio_release(pin_cmd);
    foreach (i; 0 .. _wired)
        gpio_release(pin_data[i]);
    _wired = 0;
}

SdmmcCardDetect sdmmc_hw_sensed_card()
    => _card;

Result sdmmc_hw_set_clock(ref SdmmcHost host, uint frequency)
    => _t.phase != Phase.dead && set_clock(frequency) ? Result.success : InternalResult.failed;

Result sdmmc_hw_set_bus_width(ref SdmmcHost host, SdmmcBusWidth width)
{
    if (_t.phase == Phase.dead)
        return InternalResult.failed;
    immutable uint control = read(host_control) & ~four_bit;
    write(host_control, width == SdmmcBusWidth.four ? control | four_bit : control);
    return Result.success;
}

Result sdmmc_hw_submit(ref SdmmcHost host, ref SdmmcOperation operation, ref const SdmmcCommand command)
{
    immutable size_t length = command.write_data.length + command.read_data.length;
    if (command.block_size > max_block_size || (length && length / command.block_size > ushort.max))
        return InternalResult.invalid_parameter;
    // A write from flash would report success and store junk.
    if (cast(size_t)command.write_data.ptr >> 27 == flash_window >> 27)
        return InternalResult.invalid_parameter;
    if (_t.phase == Phase.dead)
        return InternalResult.failed;
    if (read(present_state) & (length || command.response == SdmmcResponse.r1b ? inhibit_command | inhibit_data : inhibit_command))
        return InternalResult.failed;

    _t.operation = &operation;
    _t.read = command.read_data.length != 0;
    _t.buffer = _t.read ? command.read_data.ptr : command.write_data.ptr;
    _t.length = length;
    _t.response_type = command.response;
    _t.stop = length != 0 && (command.index == 18 || command.index == 25);
    _t.error = SdmmcError.none;
    _t.response = 0;
    _t.timeout = command.timeout.ticks;

    uint mode = 0;
    if (length)
    {
        immutable uint blocks = cast(uint)(length / command.block_size);
        mode = mode_dma | mode_count | (_t.read ? mode_read : 0) | (blocks > 1 || _t.stop ? mode_multiple : 0);
        clean_invalidate_buffer();
        _t.dma_address = bus_address(_t.buffer);
        write(dma_address, _t.dma_address);
        write(block_setup, blocks << 16 | dma_boundary_field | command.block_size);
        _t.blocks_left = blocks;
    }
    auto guard = irq_critical();
    issue(length ? Phase.data : command.response == SdmmcResponse.r1b ? Phase.busy : Phase.command, command.index, command.argument, mode);
    return Result.success;
}


private:

// The phase names the event that ends the command: its response, the end of the card's busy, or the end of its data.
// A host that would not reset is dead until it is reopened.
enum Phase : ubyte
{
    idle,
    command,
    busy,
    data,
    stop,
    dead,
}

struct Transfer
{
    ulong timeout;
    SdmmcOperation* operation;
    const(void)* buffer;
    size_t length;
    uint[4] response;
    uint dma_address;
    uint blocks_left;
    Phase phase;
    SdmmcResponse response_type;
    SdmmcError error;
    bool read;
    bool stop;
}

__gshared Transfer _t;
__gshared TimerRequest _deadline;
__gshared ulong _block_time;
__gshared ubyte _wired;
__gshared TimerRequest _sample_timer;
__gshared SdmmcCardChange _on_card_change;
__gshared SdmmcCardDetect _card;
__gshared SdmmcCardDetect _sampled;

enum Duration card_sample_interval = 100.msecs;

enum ubyte sdh_function = 0;
enum ubyte pin_clk = 12;
enum ubyte pin_cmd = 13;
static immutable ubyte[4] pin_data = [ 11, 10, 15, sdmmc_card_sense_gpio ];

enum uint sdh_irq = 16 + 17;
enum uint kernel_hz = 96_000_000;
enum uint max_block_size = 512;
enum uint block_bits = 1 + 8 * max_block_size + 16 + 1;

enum uint glb = 0x2000_0000;
enum uint kernel_clock = glb + 0x430, clock_gate = glb + 0x588, wifi_pll_power = glb + 0x810, wifi_pll_outputs = glb + 0x830;
enum uint kernel_clock_source = 1 << 12 | 7 << 9, kernel_clock_enable = 1 << 13;
enum uint clock_gate_sdh = 1 << 22;
enum uint wifi_pll_on = 1 << 11, wifi_pll_96m = 1 << 9;

enum uint base = 0x2006_0000;
enum uint dma_address = base + 0x00, block_setup = base + 0x04, argument = base + 0x08, transfer_command = base + 0x0C, response = base + 0x10,
    present_state = base + 0x24, host_control = base + 0x28, clock_control = base + 0x2C, interrupt_status = base + 0x30,
    interrupt_enable = base + 0x34, interrupt_signal = base + 0x38, tx_config = base + 0x118;

enum uint cached_window = 1 << 30, flash_window = 0xA000_0000;
enum uint dma_boundary = 512 * 1024, dma_boundary_field = 7 << 12;

enum uint mode_dma = 1 << 0, mode_count = 1 << 1, mode_read = 1 << 4, mode_multiple = 1 << 5;
enum uint cmd_136 = 1 << 16, cmd_48 = 2 << 16, cmd_48_busy = 3 << 16, cmd_check_crc = 1 << 19, cmd_check_index = 1 << 20, cmd_data = 1 << 21,
    cmd_abort = 3 << 22;

enum uint inhibit_command = 1 << 0, inhibit_data = 1 << 1;
enum uint four_bit = 1 << 1, bus_power_3v3 = 1 << 8 | 7 << 9;
enum uint clock_internal_enable = 1 << 0, clock_stable = 1 << 1, clock_card_enable = 1 << 2, clock_fields = 0xFFFF;
enum uint longest_data_timeout = 0xE << 16;
enum uint reset_all = 1 << 24, reset_lines = 1 << 25 | 1 << 26;
enum uint tx_internal_clock = 1 << 30;

enum uint st_command_done = 1 << 0, st_transfer_done = 1 << 1, st_dma_boundary = 1 << 3;
enum uint st_command_timeout = 1 << 16, st_command_crc = 7 << 17;
enum uint st_data_timeout = 1 << 20, st_data_crc = 3 << 21 | 1u << 31, st_dma_failed = 1 << 25 | 1 << 29;
enum uint st_errors = st_command_timeout | st_command_crc | st_data_timeout | st_data_crc | st_dma_failed;
enum uint st_all = st_command_done | st_transfer_done | st_dma_boundary | st_errors;

uint read(uint address) => volatileLoad(cast(uint*)address);
void write(uint address, uint value) { volatileStore(cast(uint*)address, value); }

bool pin_ok(ubyte requested, ubyte pad)
    => requested == ubyte.max || requested == pad;

// The controller's DMA reaches on-chip RAM only through its uncached window.
uint bus_address(const(void)* p)
    => cast(uint)cast(size_t)p & ~cached_window;

bool wait_register(uint address, uint mask, uint value)
{
    foreach (_; 0 .. 100_000)
    {
        if ((read(address) & mask) == value)
            return true;
    }
    return false;
}

bool reset(uint what)
{
    write(clock_control, read(clock_control) | what);
    return wait_register(clock_control, what, 0);
}

bool start_host(uint frequency)
{
    if (!reset(reset_all))
        return false;
    write(tx_config, read(tx_config) | tx_internal_clock);
    write(host_control, bus_power_3v3);
    write(clock_control, longest_data_timeout);
    write(interrupt_signal, 0);
    write(interrupt_enable, st_all);
    write(interrupt_status, uint.max);
    return set_clock(frequency);
}

void stop_host()
{
    irq_line_disable(sdh_irq);
    write(interrupt_signal, 0);
    write(clock_control, 0);
    write(host_control, 0);
    write(kernel_clock, read(kernel_clock) & ~kernel_clock_enable);
    write(clock_gate, read(clock_gate) & ~clock_gate_sdh);
}

// Half periods of the card clock, in kernel clocks. Zero passes the kernel clock through.
uint clock_divider(uint frequency) pure
{
    immutable uint divider = frequency >= kernel_hz ? 0 : cast(uint)((kernel_hz + 2UL * frequency - 1) / (2UL * frequency));
    return divider > 0x3FF ? 0x3FF : divider;
}

uint clock_field(uint divider) pure
    => (divider & 0xFF) << 8 | (divider >> 8) << 6;

uint block_usecs(uint divider) pure
    => block_bits * (divider ? 2 * divider : 1) / (kernel_hz / 1_000_000) + 1;

bool set_clock(uint frequency)
{
    immutable uint divider = clock_divider(frequency);
    immutable uint control = (read(clock_control) & ~clock_fields) | clock_field(divider) | clock_internal_enable;
    write(clock_control, read(clock_control) & ~clock_card_enable);
    write(clock_control, control);
    if (!wait_register(clock_control, clock_stable, clock_stable))
        return false;
    write(clock_control, control | clock_card_enable);
    _block_time = block_usecs(divider).usecs.ticks;
    return true;
}

uint response_bits(SdmmcResponse type) pure
{
    final switch (type)
    {
        case SdmmcResponse.none:
            return 0;
        case SdmmcResponse.r2:
            return cmd_136 | cmd_check_crc;
        case SdmmcResponse.r3:
            return cmd_48;
        case SdmmcResponse.r1b:
            return cmd_48_busy | cmd_check_crc | cmd_check_index;
        case SdmmcResponse.r1, SdmmcResponse.r6, SdmmcResponse.r7:
            return cmd_48 | cmd_check_crc | cmd_check_index;
    }
}

void issue(Phase phase, uint index, uint value, uint mode)
{
    _t.phase = phase;
    immutable type = phase == Phase.stop ? SdmmcResponse.r1b : _t.response_type;
    write(interrupt_status, uint.max);
    write(interrupt_signal, st_all);
    write(argument, value);
    write(transfer_command, index << 24 | response_bits(type) | (mode & mode_dma ? cmd_data : 0) | (index == 12 ? cmd_abort : 0) | mode);
    arm_deadline();
}

void arm_deadline(ulong grace = 0)
{
    oneshot_set(_deadline, mtime_read() + _t.timeout + grace, &deadline_passed);
}

void sdh_isr(uint)
{
    immutable uint status = read(interrupt_status) & st_all;
    write(interrupt_status, status);
    if (_t.phase == Phase.idle)
        return;

    if ((status & st_command_done) && !(status & (st_command_timeout | st_command_crc)) && _t.phase != Phase.stop)
        take_response();
    if (status & st_errors)
        return failed(status & (st_command_timeout | st_data_timeout) ? SdmmcError.timeout : status & (st_command_crc | st_data_crc) ? SdmmcError.crc : SdmmcError.bus);
    if (status & st_transfer_done)
        return _t.phase == Phase.data && _t.stop ? stop_card() : finish(_t.error);
    if (status & st_dma_boundary)
    {
        _t.dma_address = (_t.dma_address | (dma_boundary - 1)) + 1;
        write(dma_address, _t.dma_address);
    }
    if (!(status & st_command_done))
        return;
    if (_t.phase == Phase.command)
        finish(SdmmcError.none);
    else
        arm_deadline(_t.phase == Phase.data ? _block_time : 0);
}

// The controller drops the CRC byte of a 136-bit response, leaving register bit 8 in bit 0.
void take_response()
{
    if (_t.response_type == SdmmcResponse.r2)
    {
        uint below = 0;
        foreach (i, ref word; _t.response)
        {
            immutable uint value = read(cast(uint)(response + 4 * i));
            word = value << 8 | below >> 24;
            below = value;
        }
    }
    else if (_t.response_type != SdmmcResponse.none)
        _t.response[0] = read(response);
}

// The timeout covers one block, so a transfer that has moved since the last look earns another. A block that starts just in
// time may finish, as some cards never send data again if CMD12 cuts a single block short.
void deadline_passed(void*)
{
    if (read(interrupt_status) & st_all)
        return arm_deadline();
    if (_t.phase == Phase.data)
    {
        immutable uint left = read(block_setup) >> 16;
        if (left != _t.blocks_left)
        {
            _t.blocks_left = left;
            return arm_deadline(_block_time);
        }
    }
    failed(SdmmcError.timeout);
}

void failed(SdmmcError error)
{
    if (_t.error == SdmmcError.none)
        _t.error = error;
    if (!reset(reset_lines))
    {
        // Its DMA must not touch the buffer once the caller has it back, and without a bus clock it cannot.
        stop_host();
        _t.phase = Phase.dead;
    }
    else if (_t.phase == Phase.data)
        return stop_card();
    finish(_t.error);
}

// The controller's own CMD12 latches its first failure until a full reset, so the stop is sent from here. After a
// failure even a single block needs one, as the card may still be sending it.
void stop_card()
{
    issue(Phase.stop, 12, 0, 0);
}

void finish(SdmmcError error)
{
    timer_cancel(_deadline);
    if (_t.phase != Phase.dead)
    {
        write(interrupt_signal, 0);
        _t.phase = Phase.idle;
    }
    if (_t.read)
        clean_invalidate_buffer();
    SdmmcOperation* operation = _t.operation;
    _t.operation = null;
    sdmmc_complete(*operation, error, _t.response, SdmmcCallbackContext.interrupt);
}

// Two samples in a row settle a change.
void sample_card(void*)
{
    oneshot_set(_sample_timer, mtime_read() + card_sample_interval.ticks, &sample_card);
    if (_t.phase != Phase.idle)
        return;
    immutable SdmmcCardDetect sample = data3_rises() ? SdmmcCardDetect.present : SdmmcCardDetect.absent;
    immutable bool changed = sample == _sampled && sample != _card;
    _sampled = sample;
    if (!changed)
        return;
    _card = sample;
    if (_on_card_change)
        _on_card_change(sample);
}

// Once the pull-down lets go, a card's pull-up lifts the line within 6 us; an empty socket drifts for 15 us or more.
bool data3_rises()
{
    gpio_input_init(sdmmc_card_sense_gpio, Pull.down);
    spin(50.usecs);
    gpio_input_init(sdmmc_card_sense_gpio);
    spin(10.usecs);
    immutable bool risen = gpio_input_read(sdmmc_card_sense_gpio);
    gpio_set_function(sdmmc_card_sense_gpio, sdh_function, Pull.up);
    return risen;
}

void spin(Duration time)
{
    immutable ulong end = mtime_read() + time.ticks;
    while (mtime_read() < end) {}
}

// th.dcache.cipa a0, which LLVM cannot assemble for this core.
void clean_invalidate_buffer()
{
    asm @nogc nothrow { "fence rw, rw" ::: "memory"; }
    for (size_t offset = 0; offset < _t.length; offset += sdmmc_buffer_alignment)
        asm @nogc nothrow { ".word 0x02b5000b" :: "{a0}" (_t.buffer + offset) : "memory"; }
    asm @nogc nothrow { "fence rw, rw" ::: "memory"; }
}


unittest
{
    static assert(clock_field(clock_divider(25_000_000)) == 2 << 8);
    static assert(clock_field(clock_divider(100_000)) == ((480 & 0xFF) << 8 | 1 << 6));
    static assert(clock_divider(400_000_000) == 0 && clock_divider(kernel_hz) == 0);
    static assert(clock_divider(kernel_hz - 1) == 1 && clock_divider(48_000_000) == 1);
    static assert(clock_divider(47_999_999) == 2);
    static assert(clock_divider(46_900) == 0x3FF && clock_divider(1) == 0x3FF);

    static assert(block_usecs(0) == 43 && block_usecs(1) == 86 && block_usecs(2) == 172);
    static assert(block_usecs(0x3FF) == 87_680);
}
