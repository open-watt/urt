// BLSP1 QUP1 SPI, FIFO mode with chip select held over the entire transfer.
module urt.driver.qualcomm.spi;

import urt.atomic : MemoryOrder, atomicExchange, atomicStore;
import urt.driver.qualcomm.qup;
version (IPQ4018)
{
    import urt.driver.qualcomm.tlmm : gpio_count, gpio_output_init, gpio_output_set, gpio_restore, gpio_save, gpio_set_function;
    import urt.time : get_time, msecs;
}
else
    import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.spi : SpiBus, SpiBusConfig, SpiCallbackContext, SpiError, SpiOperation, SpiTransfer, spi_complete;
import urt.result : Result, InternalResult;

nothrow @nogc:

enum uint num_spi = 1;
enum size_t spi_max_transfer = size_t.max;

uint spi_count() => num_spi;

bool spi_hw_open(ref SpiBus bus, uint, ref const SpiBusConfig config)
{
    if (config.sck_gpio != ubyte.max || config.mosi_gpio != ubyte.max || config.miso_gpio != ubyte.max)
        return false;
    version (IPQ4018)
    {
        if (config.cs_gpio >= gpio_count())
            return false;
        foreach (pin; spi_pins)
            if (config.cs_gpio == pin)
                return false;
        enum cs_line = 0;
    }
    else
    {
        if (config.cs_line >= num_cs || config.cs_gpio != ubyte.max)
            return false;
        immutable cs_line = config.cs_line;
    }
    if (atomicExchange!(MemoryOrder.acq_rel)(&_claimed, cast(ubyte)1))
        return false;
    immutable rate = qup_clock_on(spi_apps_cbcr, spi_apps_rcgr, config.frequency);
    if (!rate)
    {
        atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
        return false;
    }
    // RouterBOOT leaves the mini-core and I/O modes configured for its own transfers.
    qup[qup_sw_reset] = 1;
    if (!qup.set_state(state_reset))
    {
        atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
        return false;
    }
    _io_control = io_c_no_tri_state | (cs_line << io_c_cs_select_shift) | (config.mode & 2 ? io_c_clk_idle_high : 0);
    _spi_config = (config.mode & 1 ? 0 : spi_config_input_first) | (rate >= hs_min_hz ? spi_config_hs_mode : 0);
    _chunk = qup.fifo_words();
    qup[spi_error_flags_en] = spi_error_clk_over_run | spi_error_clk_under_run;
    version (IPQ4018)
    {
        _cs_gpio = config.cs_gpio;
        _saved_cs = gpio_save(_cs_gpio);
        gpio_output_init(_cs_gpio, true);
        foreach (i, pin; spi_pins)
        {
            _saved_pins[i] = gpio_save(pin);
            gpio_set_function(pin, 2);
        }
    }
    else
    {
        irq_handler_set(qup_irq, &spi_isr);
        irq_line_enable(qup_irq);
    }
    return true;
}

void spi_hw_close(ref SpiBus)
{
    version (IPQ4018)
    {
        foreach (i, pin; spi_pins)
            gpio_restore(pin, _saved_pins[i]);
        gpio_restore(_cs_gpio, _saved_cs);
    }
    else
    {
        irq_line_disable(qup_irq);
        irq_handler_set(qup_irq, null);
    }
    atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
}

Result spi_hw_submit(ref SpiBus bus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    version (IPQ6010)
        auto guard = irq_critical();
    if (!transfer.duplex && transfer.read_data.length > size_t.max - transfer.write_data.length)
        return InternalResult.invalid_parameter;
    if (!qup.set_state(state_reset))
        return InternalResult.failed;
    qup[qup_io_m_modes] = qup[qup_io_m_modes] & ~(io_m_mode_mask | io_m_pack_en | io_m_unpack_en);
    qup[spi_config] = _spi_config;
    qup[qup_config] = (qup[qup_config] & ~(config_mini_core_mask | config_no_input | config_no_output)) | config_mini_core_spi;
    qup[qup_operational_mask] = 0;
    qup[qup_error_flags] = qup[qup_error_flags];
    qup[spi_error_flags] = qup[spi_error_flags];
    qup[spi_io_control] = _io_control;
    version (IPQ4018)
        gpio_output_set(_cs_gpio, false);
    else
        qup[spi_io_control] = _io_control | io_c_force_cs;

    _tx = cast(const(ubyte)[])transfer.write_data;
    _rx = cast(ubyte[])transfer.read_data;
    _rx_start = transfer.duplex ? 0 : _tx.length;
    _total = _rx_start + _rx.length > _tx.length ? _rx_start + _rx.length : _tx.length;
    _at = 0;
    if (!load())
    {
        version (IPQ4018)
            gpio_output_set(_cs_gpio, true);
        qup.set_state(state_reset);
        qup[spi_io_control] = _io_control;
        _tx = null;
        _rx = null;
        return InternalResult.failed;
    }
    version (IPQ4018)
    {
        // RouterBOOT consumers need completion at boot. Bound each hardware FIFO load.
        SpiError error = SpiError.none;
        for (;;)
        {
            immutable deadline = get_time() + 2.msecs;
            do
            {
                error = drain();
                if (error != SpiError.none || _at == _end)
                    break;
                if (get_time() >= deadline)
                    error = SpiError.bus;
            }
            while (error == SpiError.none);
            if (error != SpiError.none || _at == _total)
                break;
            if (!load())
            {
                error = SpiError.bus;
                break;
            }
        }
        finish(operation, error, SpiCallbackContext.thread);
    }
    else
        _operation = &operation;
    return Result.success;
}

Result spi_hw_cancel(ref SpiBus, ref SpiOperation)
    => InternalResult.unsupported;

Result spi_hw_suspend(ref SpiBus)
    => InternalResult.unsupported;

Result spi_hw_resume(ref SpiBus)
    => InternalResult.unsupported;


private:

enum Qup qup = Qup(0x078B_5000);
enum uint qup_irq = 32 + 95;
enum uint spi_apps_cbcr = 0x02004;
enum uint spi_apps_rcgr = 0x02024;

enum uint spi_config = 0x0300;
enum uint spi_io_control = 0x0304;
enum uint spi_error_flags = 0x0308;
enum uint spi_error_flags_en = 0x030C;

enum uint config_mini_core_spi = 1 << 8;
enum uint spi_config_hs_mode = 1 << 10, spi_config_input_first = 1 << 9;
enum uint io_c_force_cs = 1 << 11, io_c_clk_idle_high = 1 << 10, io_c_cs_select_shift = 2, io_c_no_tri_state = 1 << 0;
enum uint spi_error_clk_over_run = 1 << 1, spi_error_clk_under_run = 1 << 0;

version (IPQ4018)
{
    immutable uint[3] spi_pins = [55, 56, 57];
    __gshared uint[spi_pins.length] _saved_pins;
    __gshared uint _saved_cs;
    __gshared ubyte _cs_gpio;
}
else
{
    enum uint num_cs = 4;
    __gshared SpiOperation* _operation;
}
enum uint hs_min_hz = 26_000_000;

shared ubyte _claimed;
__gshared const(ubyte)[] _tx;
__gshared ubyte[] _rx;
__gshared size_t _rx_start;
__gshared size_t _total;
__gshared size_t _at;
__gshared size_t _end;
__gshared size_t _chunk;
__gshared uint _width;
__gshared uint _io_control;
__gshared uint _spi_config;

// RESET clears the counts, PAUSE takes the output words, RUN shifts them. Whole words go four bytes to a FIFO entry, most significant first.
bool load()
{
    immutable left = _total - _at;
    _width = left >= 4 ? 4 : 1;
    immutable n = cast(uint)(left / _width < _chunk ? left / _width : _chunk);
    _end = _at + n * _width;
    if (!qup.set_state(state_reset))
        return false;
    qup[qup_config] = (qup[qup_config] & ~config_n) | (_width * 8 - 1);
    qup[qup_mx_read_cnt] = n;
    qup[qup_mx_write_cnt] = n;
    qup[qup_mx_input_cnt] = 0;
    qup[qup_mx_output_cnt] = 0;
    if (!qup.set_state(state_run) || !qup.set_state(state_pause))
        return false;
    for (size_t at = _at; at < _end; at += _width)
    {
        uint word = 0;
        foreach (i; 0 .. _width)
            word |= (at + i < _tx.length ? _tx[at + i] : 0) << (24 - 8 * i);
        qup[qup_output_fifo] = word;
    }
    return qup.set_state(state_run);
}

SpiError acknowledge()
{
    immutable qup_errors = qup[qup_error_flags], spi_errors = qup[spi_error_flags];
    qup[qup_error_flags] = qup_errors;
    qup[spi_error_flags] = spi_errors;
    qup[qup_operational] = qup[qup_operational] & (op_in_service | op_out_service);

    return qup_errors | spi_errors ? SpiError.bus : SpiError.none;
}

SpiError drain()
{
    immutable error = acknowledge();
    if (error != SpiError.none)
        return error;
    while (_at < _end && (qup[qup_operational] & op_in_fifo_not_empty))
    {
        immutable word = qup[qup_input_fifo];
        foreach (i; 0 .. _width)
        {
            if (_at >= _rx_start && _at - _rx_start < _rx.length)
                _rx[_at - _rx_start] = cast(ubyte)(word >> (8 * (_width - 1 - i)));
            ++_at;
        }
    }
    return SpiError.none;
}

version (IPQ6010)
void spi_isr(uint)
{
    SpiOperation* operation = _operation;
    if (!operation)
    {
        acknowledge();
        return;
    }
    immutable error = drain();
    if (error != SpiError.none || _at == _total)
        return finish(*operation, error, SpiCallbackContext.interrupt);
    if (_at == _end && !load())
        finish(*operation, SpiError.bus, SpiCallbackContext.interrupt);
}

void finish(ref SpiOperation operation, SpiError error, SpiCallbackContext context)
{
    version (IPQ6010)
        _operation = null;
    version (IPQ4018)
        gpio_output_set(_cs_gpio, true);
    if (!qup.set_state(state_reset))
        error = SpiError.bus;
    qup[spi_io_control] = _io_control;
    _tx = null;
    _rx = null;
    spi_complete(operation, error, context);
}
