// SPI on BLSP1 QUP1, the boot NOR's controller, in FIFO mode a load at a time with chip select forced for the whole transfer. The
// QUP's interrupt drains each load and starts the next. Its pins are set up by the bootloader.
module urt.driver.ipq6010.spi;

import urt.atomic : MemoryOrder, atomicExchange, atomicStore;
import urt.driver.ipq6010.qup;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.spi : SpiBus, SpiBusConfig, SpiCallbackContext, SpiError, SpiOperation, SpiTransfer, spi_complete;
import urt.result : Result, InternalResult;

nothrow @nogc:

enum uint num_spi = 1;
enum size_t spi_max_transfer = size_t.max;

uint spi_count() => num_spi;

bool spi_hw_open(ref SpiBus bus, uint, ref const SpiBusConfig config)
{
    if (config.cs_line >= num_cs || config.cs_gpio != ubyte.max || config.sck_gpio != ubyte.max || config.mosi_gpio != ubyte.max || config.miso_gpio != ubyte.max)
        return false;
    if (atomicExchange!(MemoryOrder.acq_rel)(&_claimed, cast(ubyte)1))
        return false;
    immutable rate = qup_clock_on(spi_apps_cbcr, spi_apps_rcgr, config.frequency);
    if (!rate)
    {
        atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
        return false;
    }
    _io_control = io_c_no_tri_state | (config.cs_line << io_c_cs_select_shift) | (config.mode & 2 ? io_c_clk_idle_high : 0);
    _spi_config = (config.mode & 1 ? 0 : spi_config_input_first) | (rate >= hs_min_hz ? spi_config_hs_mode : 0);
    _chunk = qup.fifo_words();
    qup[spi_error_flags_en] = spi_error_clk_over_run | spi_error_clk_under_run;
    irq_handler_set(qup_irq, &spi_isr);
    irq_line_enable(qup_irq);
    return true;
}

void spi_hw_close(ref SpiBus)
{
    irq_line_disable(qup_irq);
    irq_handler_set(qup_irq, null);
    atomicStore!(MemoryOrder.release)(_claimed, cast(ubyte)0);
}

Result spi_hw_submit(ref SpiBus bus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    auto guard = irq_critical();
    if (!qup.set_state(state_reset))
        return InternalResult.failed;
    qup[qup_io_m_modes] = qup[qup_io_m_modes] & ~(io_m_mode_mask | io_m_pack_en | io_m_unpack_en);
    qup[spi_config] = _spi_config;
    qup[qup_config] = (qup[qup_config] & ~(config_mini_core_mask | config_no_input | config_no_output | config_n)) | config_mini_core_spi | 7;
    qup[qup_operational_mask] = 0;
    qup[qup_error_flags] = qup[qup_error_flags];
    qup[spi_error_flags] = qup[spi_error_flags];
    qup[spi_io_control] = _io_control;
    qup[spi_io_control] = _io_control | io_c_force_cs;

    _tx = cast(const(ubyte)[])transfer.write_data;
    _rx = cast(ubyte[])transfer.read_data;
    _rx_start = transfer.duplex ? 0 : _tx.length;
    _total = _rx_start + _rx.length > _tx.length ? _rx_start + _rx.length : _tx.length;
    _at = 0;
    _operation = &operation;
    if (!load())
    {
        _operation = null;
        qup.set_state(state_reset);
        qup[spi_io_control] = _io_control;
        return InternalResult.failed;
    }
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

enum uint num_cs = 4;
enum uint hs_min_hz = 26_000_000;

shared ubyte _claimed;
__gshared SpiOperation* _operation;
__gshared const(ubyte)[] _tx;
__gshared ubyte[] _rx;
__gshared size_t _rx_start;
__gshared size_t _total;
__gshared size_t _at;
__gshared size_t _end;
__gshared size_t _chunk;
__gshared uint _io_control;
__gshared uint _spi_config;

// RESET clears the counts, PAUSE takes the output words, RUN shifts them.
bool load()
{
    _end = _total - _at < _chunk ? _total : _at + _chunk;
    immutable n = cast(uint)(_end - _at);
    if (!qup.set_state(state_reset))
        return false;
    qup[qup_mx_read_cnt] = n;
    qup[qup_mx_write_cnt] = n;
    qup[qup_mx_input_cnt] = 0;
    qup[qup_mx_output_cnt] = 0;
    if (!qup.set_state(state_run) || !qup.set_state(state_pause))
        return false;
    foreach (i; _at .. _end)
        qup[qup_output_fifo] = (i < _tx.length ? _tx[i] : 0) << 24;
    return qup.set_state(state_run);
}

void spi_isr(uint)
{
    immutable qup_errors = qup[qup_error_flags], spi_errors = qup[spi_error_flags];
    qup[qup_error_flags] = qup_errors;
    qup[spi_error_flags] = spi_errors;
    qup[qup_operational] = qup[qup_operational] & (op_in_service | op_out_service);

    SpiOperation* operation = _operation;
    if (!operation)
        return;
    if (qup_errors | spi_errors)
        return finish(*operation, SpiError.bus);
    for (; _at < _end && (qup[qup_operational] & op_in_fifo_not_empty); ++_at)
    {
        immutable word = qup[qup_input_fifo];
        if (_at >= _rx_start && _at - _rx_start < _rx.length)
            _rx[_at - _rx_start] = cast(ubyte)word;
    }
    if (_at < _end)
        return;
    if (_at == _total)
        return finish(*operation, SpiError.none);
    if (!load())
        finish(*operation, SpiError.bus);
}

void finish(ref SpiOperation operation, SpiError error)
{
    _operation = null;
    if (!qup.set_state(state_reset))
        error = SpiError.bus;
    qup[spi_io_control] = _io_control;
    spi_complete(operation, error, SpiCallbackContext.interrupt);
}
