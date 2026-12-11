module urt.driver.bl_common.i2c;

version (BL618) version = McuI2c;
else version (BL808_M0) version = McuI2c;

version (McuI2c):

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bl_common.clock : peripheral_xclk_hz;
import urt.driver.bl_common.gpio : gpio_count, gpio_input_init, gpio_input_read, gpio_output_init, gpio_release, gpio_set_function;
import urt.driver.gpio : Pull;
import urt.driver.i2c : I2cAddressMode, I2cBus, I2cBusConfig, I2cCallbackContext, I2cError,
    I2cOperation, I2cTransfer, i2c_clear_bus, i2c_complete;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.timer : TimerRequest, oneshot_set, timer_cancel;
import urt.result : Result, InternalResult;
import urt.time : getTime, usecs;

nothrow @nogc:

enum uint num_i2c = 1;
enum bool has_i2c_cancel = true;

uint i2c_count() => num_i2c;

bool i2c_hw_open(ref I2cBus bus, ubyte, ref const I2cBusConfig settings)
{
    // Pins are selected by the board. Even pads carry SCL, odd pads carry SDA.
    if (settings.sda_gpio >= gpio_count() || settings.scl_gpio >= gpio_count() ||
        !(settings.sda_gpio & 1) || (settings.scl_gpio & 1) || settings.frequency > 400_000)
        return false;
    const uint source = peripheral_xclk_hz();
    const uint divider = (source + 1024 * settings.frequency - 1) / (1024 * settings.frequency);
    if (!divider || divider > 256)
        return false;
    const uint cycles = 4 * settings.frequency * divider;
    const uint phase = (source + cycles - 1) / cycles - 1;

    _pins = settings;
    _clock_before = read(clock_control);
    _gate_was_enabled = (read(clock_gate) & peripheral_gate) != 0;
    write(clock_gate, read(clock_gate) | peripheral_gate);
    write(clock_control, _clock_before & ~clock_enable);
    const uint clock = (_clock_before & ~clock_fields) | xclk_select | ((divider - 1) << 16);
    write(clock_control, clock);
    write(clock_control, clock | clock_enable);
    reset_controller();
    if (!recover_bus())
    {
        power_down();
        return false;
    }
    write(period_start, phase * 0x01010101);
    write(period_stop, phase * 0x01010101);
    write(period_data, phase * 0x01010101);
    irq_handler_set(i2c_irq, &handle_interrupt);
    irq_line_enable(i2c_irq);
    return true;
}

void i2c_hw_close(ref I2cBus)
{
    irq_line_disable(i2c_irq);
    irq_handler_set(i2c_irq, null);
    power_down();
}

Result i2c_hw_submit(ref I2cBus, ref I2cOperation operation, ref const I2cTransfer transfer)
{
    const size_t read_length = transfer.read_data.length;
    const size_t write_length = transfer.write_data.length;
    if (read_length > 256 || write_length > 256 || (read_length && write_length > 4))
        return InternalResult.unsupported;

    auto guard = irq_critical();
    if (read(bus_status) & 1)
        return InternalResult.failed;

    const ulong now = getTime().ticks;
    const ulong duration = cast(ulong)transfer.timeout.ticks;
    if (duration >= ulong.max - now || !oneshot_set(_deadline, now + duration, &timeout))
        return InternalResult.failed;

    uint ctrl = clock_stretch | (uint(transfer.address) << 8);
    if (transfer.address_mode == I2cAddressMode.ten_bit)
        ctrl |= ten_bit_address;
    if (read_length)
    {
        ctrl |= read_direction | (cast(uint)(read_length - 1) << 20);
        if (write_length)
        {
            const data = cast(const(ubyte)[])transfer.write_data;
            uint prefix;
            foreach (i, byte_in; data)
                prefix |= uint(byte_in) << (i * 8);
            write(sub_address, prefix);
            ctrl |= sub_address_enable | (cast(uint)(write_length - 1) << 5);
        }
        _tx = null;
    }
    else
    {
        ctrl |= cast(uint)(write_length - 1) << 20;
        _tx = cast(const(ubyte)[])transfer.write_data;
    }

    _rx = cast(ubyte[])transfer.read_data;
    _transferred = 0;
    _operation = &operation;
    write(fifo_control, fifo_clear);
    write(fifo_count, 0);
    _enabled_irqs = terminal_irqs | (read_length ? rx_ready : tx_ready);
    update_interrupts();
    if (_tx.length)
        fill_tx();
    write(config, ctrl | enable);
    return Result.success;
}

Result i2c_hw_cancel(ref I2cBus, ref I2cOperation operation)
{
    {
        auto guard = irq_critical();
        if (_operation !is &operation)
            return InternalResult.invalid_parameter;
        detach();
    }
    recover_bus();
    i2c_complete(operation, I2cError.none, I2cCallbackContext.thread, false, true);
    return Result.success;
}

private:

enum uint config = 0x2000_A300;
enum uint interrupts = config + 4;
enum uint sub_address = config + 8;
enum uint bus_status = config + 12;
enum uint period_start = config + 0x10;
enum uint period_stop = config + 0x14;
enum uint period_data = config + 0x18;
enum uint fifo_control = config + 0x80;
enum uint fifo_count = config + 0x84;
enum uint tx_fifo = config + 0x88;
enum uint rx_fifo = config + 0x8C;
enum uint i2c_irq = 16 + 32;
enum uint clock_gate = 0x2000_0584;
enum uint clock_control = 0x2000_0180;
enum uint peripheral_gate = 1 << 19;
enum uint clock_enable = 1 << 24;
enum uint xclk_select = 1 << 25;
enum uint clock_fields = clock_enable | xclk_select | (0xFF << 16);
enum uint enable = 1;
enum uint read_direction = 1 << 1;
enum uint clock_stretch = 1 << 3;
enum uint sub_address_enable = 1 << 4;
enum uint ten_bit_address = 1 << 7;
enum uint fifo_clear = 3 << 2;
enum uint end_packet = 1;
enum uint tx_ready = 1 << 1;
enum uint rx_ready = 1 << 2;
enum uint nack = 1 << 3;
enum uint arbitration_lost = 1 << 4;
enum uint fifo_error = 1 << 5;
enum uint terminal_irqs = end_packet | nack | arbitration_lost | fifo_error;
enum uint all_irqs = terminal_irqs | tx_ready | rx_ready;
enum uint clear_latched = (end_packet | nack | arbitration_lost) << 16;

__gshared I2cBusConfig _pins;
__gshared bool _gate_was_enabled;
__gshared uint _clock_before, _enabled_irqs;
__gshared TimerRequest _deadline;
__gshared I2cOperation* _operation;
__gshared const(ubyte)[] _tx;
__gshared ubyte[] _rx;
__gshared size_t _transferred;

uint read(uint address) => volatileLoad(cast(uint*)address);
void write(uint address, uint value) { volatileStore(cast(uint*)address, value); }

void update_interrupts(uint clear = 0)
    => write(interrupts, ((all_irqs & ~_enabled_irqs) << 8) | (_enabled_irqs << 24) | clear);

void drive_low(uint pin, bool low)
{
    if (low)
        gpio_output_init(pin, false);
    else
        gpio_input_init(pin, _pins.internal_pullups ? Pull.up : Pull.none);
}

bool recover_bus()
{
    const bool result = i2c_clear_bus!(drive_low, gpio_input_read)(_pins.sda_gpio, _pins.scl_gpio, 5.usecs);
    const pull = _pins.internal_pullups ? Pull.up : Pull.none;
    gpio_set_function(_pins.sda_gpio, 5, pull);
    gpio_set_function(_pins.scl_gpio, 5, pull);
    return result;
}

void reset_controller()
{
    _enabled_irqs = 0;
    update_interrupts(clear_latched);
    write(config, 0);
    write(fifo_control, fifo_clear);
    write(bus_status, 1 << 1);
}

void power_down()
{
    reset_controller();
    gpio_release(_pins.sda_gpio);
    gpio_release(_pins.scl_gpio);
    write(clock_control, read(clock_control) & ~clock_enable);
    write(clock_control, _clock_before);
    if (!_gate_was_enabled)
        write(clock_gate, read(clock_gate) & ~peripheral_gate);
}

void fill_tx()
{
    while (_transferred < _tx.length && (read(fifo_count) & 3))
    {
        uint word;
        for (uint i = 0; i < 4 && _transferred < _tx.length; ++i)
            word |= uint(_tx[_transferred++]) << (i * 8);
        write(tx_fifo, word);
    }
    if (_transferred == _tx.length)
    {
        _enabled_irqs &= ~tx_ready;
        update_interrupts();
    }
}

void drain_rx()
{
    while (_transferred < _rx.length && (read(fifo_count) & (3 << 8)))
    {
        const uint word = read(rx_fifo);
        for (uint i = 0; i < 4 && _transferred < _rx.length; ++i)
            _rx[_transferred++] = cast(ubyte)(word >> (i * 8));
    }
}

void detach()
{
    reset_controller();
    timer_cancel(_deadline);
    _operation = null;
    _tx = null;
    _rx = null;
}

void timeout(void*)
{
    I2cOperation* operation;
    {
        auto guard = irq_critical();
        operation = _operation;
        if (!operation)
            return;
        detach();
    }
    recover_bus();
    i2c_complete(*operation, I2cError.timeout, I2cCallbackContext.interrupt);
}

void handle_interrupt(uint)
{
    auto guard = irq_critical();
    I2cOperation* operation = _operation;
    if (!operation)
        return;
    const uint status = read(interrupts) & _enabled_irqs;

    I2cError error;
    if (status & arbitration_lost)
        error = I2cError.arbitration_lost;
    else if (status & nack)
        error = I2cError.nack;
    else if (status & fifo_error)
        error = I2cError.bus;
    else
    {
        if (_rx.length)
            drain_rx();
        if (!(status & end_packet))
        {
            if (status & tx_ready)
                fill_tx();
            return;
        }
        if (_transferred != _rx.length + _tx.length)
            error = I2cError.bus;
    }

    detach();
    i2c_complete(*operation, error, I2cCallbackContext.interrupt);
}
