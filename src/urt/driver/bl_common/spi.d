module urt.driver.bl_common.spi;

version (BL618) version = McuSpi;
else version (BL808_M0) version = McuSpi;

version (McuSpi):

import core.volatile : volatileLoad, volatileStore;

import urt.driver.bl_common.clock : peripheral_xclk_hz;
import urt.driver.bl_common.gpio : gpio_count, gpio_output_init, gpio_output_set, gpio_release, gpio_set_function;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.spi : SpiBus, SpiBusConfig, SpiCallbackContext, SpiError, SpiOperation, SpiOperationState, SpiTransfer, spi_complete;
import urt.result : InternalResult, Result;

nothrow @nogc:

enum uint num_spi = 1;
enum size_t spi_max_transfer = size_t.max / 2;

uint spi_count() => num_spi;

bool spi_hw_open(ref SpiBus bus, uint, ref const SpiBusConfig settings)
{
    version (BL618)
    {
        enum sck_lane = 1;
        enum mosi_lane = 3;
    }
    else
    {
        enum sck_lane = 3;
        enum mosi_lane = 1;
    }
    if (_open || settings.cs_line != ubyte.max ||
        !matches_pin(settings.sck_gpio, sck_lane) || !matches_pin(settings.miso_gpio, 2) ||
        !matches_pin(settings.mosi_gpio, mosi_lane) ||
        (settings.cs_gpio != ubyte.max && (settings.cs_gpio >= gpio_count() ||
            settings.cs_gpio == settings.sck_gpio || settings.cs_gpio == settings.miso_gpio ||
            settings.cs_gpio == settings.mosi_gpio)))
        return false;

    const hz = peripheral_xclk_hz();
    const ulong prescale = divide_up(hz, 512UL * settings.frequency);
    if (!prescale || prescale > 32)
        return false;
    const uint period = cast(uint)divide_up(hz, 2UL * settings.frequency * prescale) - 1;

    auto guard = irq_critical();
    _open = true;
    _suspended = false;
    _settings = settings;
    _clock_before = read(clock_control);
    _mode_before = read(pad_control);
    _gate_was_enabled = (read(clock_gate) & clock_gate_spi) != 0;
    write(clock_gate, read(clock_gate) | clock_gate_spi);
    write(clock_control, _clock_before & ~clock_enable);
    const bool route_data = settings.mosi_gpio != ubyte.max || settings.miso_gpio != ubyte.max;
    const uint clock_mask = clock_select_mask | (route_data ? group_swap : 0);
    const uint clock = (_clock_before & ~clock_mask) | xclk_select | cast(uint)(prescale - 1);
    write(clock_control, clock);
    write(clock_control, clock | clock_enable);
    write(pad_control, (_mode_before & ~(route_data ? data_swap : 0)) | pad_master);

    if (settings.cs_gpio != ubyte.max)
        gpio_output_init(settings.cs_gpio, true);
    route(settings.sck_gpio);
    route(settings.miso_gpio);
    route(settings.mosi_gpio);

    _config = (settings.mode & 2 ? clock_idle_high : 0) | (settings.mode & 1 ? 0 : sample_first_edge);
    write(config, _config);
    write(period0, period * 0x01010101);
    write(period1, period);
    write(fifo_control, fifo_clear);
    write(interrupts, mask_all | clear_latched);
    irq_handler_set(spi_irq, &handle_interrupt);
    irq_line_enable(spi_irq);
    return true;
}

void spi_hw_close(ref SpiBus)
{
    auto guard = irq_critical();
    irq_line_disable(spi_irq);
    irq_handler_set(spi_irq, null);
    write(config, 0);
    release(_settings.sck_gpio);
    release(_settings.mosi_gpio);
    release(_settings.miso_gpio);
    release(_settings.cs_gpio);
    write(pad_control, (read(pad_control) & ~(pad_master | data_swap)) | (_mode_before & (pad_master | data_swap)));
    write(clock_control, read(clock_control) & ~clock_enable);
    write(clock_control, _clock_before);
    if (!_gate_was_enabled)
        write(clock_gate, read(clock_gate) & ~clock_gate_spi);
    _open = false;
}

Result spi_hw_submit(ref SpiBus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    auto guard = irq_critical();
    if (_suspended)
        return InternalResult.failed;

    _tx = cast(const(ubyte)[])transfer.write_data;
    _rx = cast(ubyte[])transfer.read_data;
    _rx_start = transfer.duplex ? 0 : _tx.length;
    _length = transfer.duplex ? _tx.length : _tx.length + _rx.length;
    _index = 0;
    _operation = &operation;
    write(fifo_control, fifo_clear);
    write(interrupts, active_interrupts | clear_latched);
    select(true);
    write(config, _config | master_enable);
    queue_byte();
    return Result.success;
}

Result spi_hw_cancel(ref SpiBus, ref SpiOperation operation)
{
    {
        auto guard = irq_critical();
        if (_operation !is &operation)
            return InternalResult.invalid_parameter;
        stop();
    }
    spi_complete(operation, SpiOperationState.cancelled, SpiError.none, SpiCallbackContext.thread);
    return Result.success;
}

Result spi_hw_suspend(ref SpiBus)
{
    if (_settings.mosi_gpio == ubyte.max)
        return InternalResult.unsupported;
    release(_settings.mosi_gpio);
    _suspended = true;
    return Result.success;
}

Result spi_hw_resume(ref SpiBus)
{
    if (_settings.mosi_gpio == ubyte.max)
        return InternalResult.unsupported;
    route(_settings.mosi_gpio);
    _suspended = false;
    return Result.success;
}

private:

enum uint config = 0x2000_A200;
enum uint interrupts = config + 0x04;
enum uint period0 = config + 0x10;
enum uint period1 = config + 0x14;
enum uint fifo_control = config + 0x80;
enum uint fifo_count = config + 0x84;
enum uint tx_fifo = config + 0x88;
enum uint rx_fifo = config + 0x8C;
enum uint clock_control = 0x2000_01B0;
enum uint pad_control = 0x2000_0510;
enum uint clock_gate = 0x2000_0584;
enum uint spi_irq = 16 + 27;

enum uint clock_gate_spi = 1 << 18;
enum uint clock_enable = 1 << 8;
enum uint xclk_select = 1 << 9;
enum uint clock_select_mask = clock_enable | xclk_select | 0x1F;
enum uint group_swap = 0xF << 16;
enum uint pad_master = 1 << 12;
enum uint data_swap = 1 << 13;
enum uint master_enable = 1;
enum uint clock_idle_high = 1 << 4;
enum uint sample_first_edge = 1 << 5;
enum uint fifo_clear = 3 << 2;
enum uint rx_count_mask = 0x3F << 8;
enum uint transfer_end = 1;
enum uint fifo_error = 1 << 5;
enum uint mask_all = 0x3F << 8;
enum uint clear_latched = (1 << 16) | (1 << 19) | (1 << 20);
enum uint active_interrupts = (mask_all & ~((transfer_end | fifo_error) << 8)) | ((transfer_end | fifo_error) << 24);

__gshared bool _open, _suspended, _gate_was_enabled;
__gshared SpiBusConfig _settings;
__gshared uint _clock_before, _mode_before, _config;
__gshared SpiOperation* _operation;
__gshared const(ubyte)[] _tx;
__gshared ubyte[] _rx;
__gshared size_t _rx_start, _length, _index;

uint read(uint address) => volatileLoad(cast(uint*)address);
void write(uint address, uint value) { volatileStore(cast(uint*)address, value); }

ulong divide_up(ulong numerator, ulong denominator)
    => (numerator + denominator - 1) / denominator;

bool matches_pin(ubyte pin, uint lane)
    => pin == ubyte.max || (pin < gpio_count() && (pin & 3) == lane);

void route(ubyte pin)
{
    if (pin != ubyte.max)
        gpio_set_function(pin, 1);
}

void release(ubyte pin)
{
    if (pin != ubyte.max)
        gpio_release(pin);
}

void select(bool active)
{
    if (_settings.cs_gpio != ubyte.max)
        gpio_output_set(_settings.cs_gpio, !active);
}

void queue_byte()
    => write(tx_fifo, _index < _tx.length ? _tx[_index] : 0);

void stop()
{
    write(config, _config);
    select(false);
    write(interrupts, mask_all | clear_latched);
    write(fifo_control, fifo_clear);
    _operation = null;
    _tx = null;
    _rx = null;
}

void handle_interrupt(uint)
{
    const status = read(interrupts);
    write(interrupts, active_interrupts | clear_latched);
    SpiOperation* operation = _operation;
    if (!operation)
    {
        write(interrupts, mask_all | clear_latched);
        return;
    }

    SpiError error;
    if (status & fifo_error)
        error = SpiError.bus;
    else if (!(status & transfer_end))
        return;
    else if (!(read(fifo_count) & rx_count_mask))
        error = SpiError.bus;
    else
    {
        const byte_in = cast(ubyte)read(rx_fifo);
        if (_index >= _rx_start && _index - _rx_start < _rx.length)
            _rx[_index - _rx_start] = byte_in;
        if (++_index < _length)
        {
            queue_byte();
            return;
        }
    }

    stop();
    spi_complete(*operation, error, SpiCallbackContext.interrupt);
}
