// SPI master driver. One device per bus: the wiring, clock, mode, and
// optional chip-select are fixed at open. The chip select is either a GPIO
// (cs_gpio) or one of the controller's own lines (cs_line); with neither
// the device is permanently selected. A controller drives one device even
// with several cs_lines: a second open of its port is refused. A pin left
// at ubyte.max is routed by the backend: fixed by the SoC or set up by the
// bootloader.
//
// A transfer holds chip select for its whole length: write_data is clocked
// out, then read_data is clocked in. A duplex transfer instead clocks both
// on the same edges, and its buffers are the same length. SPI is
// master-clocked so a transfer's duration is bounded by its length; there
// is no timeout. Completion is signalled from the controller's interrupt;
// a controller with none completes in thread context inside spi_submit,
// yielding a calling fibre while it waits -- see the callback contract on
// SpiOperation.
//
// A bus has one owner: its calls come from one thread and never overlap;
// only completion arrives from another context.
//
// A backend takes the buffers as given, and refuses a transfer whose
// buffers it cannot use rather than copying them. On ESP32 a buffer over 4
// bytes must be in internal DMA-capable RAM (not flash, rodata or PSRAM),
// and a read buffer must meet the chip's DMA receive alignment: 4 bytes on
// the ESP32, S2, S3, C2, C3, C6 and H2; on the P4, whose internal RAM is
// cached, the cache line in both address and length, so a shorter read is
// refused there.
//
// Some boards multiplex the data pins with other functions (e.g. push
// buttons behind a display's MOSI). spi_suspend releases the MOSI pin
// to software GPIO control so it can be re-initialized and sampled;
// spi_resume routes it back to the peripheral and restores it as an
// output. No operation may be pending across either call.
//
// num_spi is a compile-time upper bound used to remove unsupported backends. spi_count() returns the actual number of usable controllers.
// spi_max_transfer bounds each direction of a transfer; spi_submit refuses a longer one.
//
// Each backend exports the functions below. spi_hw_submit either fails without completing the operation, or succeeds and completes it: later
// from the interrupt, or before it returns on a backend with no completion event.
//   uint spi_count();
//   bool spi_hw_open(ref SpiBus, uint port, ref const SpiBusConfig);
//   void spi_hw_close(ref SpiBus);
//   Result spi_hw_submit(ref SpiBus, ref SpiOperation, ref const SpiTransfer);
//   Result spi_hw_cancel(ref SpiBus, ref SpiOperation);
//   Result spi_hw_suspend(ref SpiBus);
//   Result spi_hw_resume(ref SpiBus);

module urt.driver.spi;

import urt.atomic;
import urt.attribute : critical;
import urt.exception : critical_assert;
import urt.result : Result, InternalResult;

version (IPQ4018) version = QualcommQup;
else version (IPQ6010) version = QualcommQup;

version (Espressif)
    public import urt.driver.esp32.spi;
else version (MT7621)
    public import urt.driver.mt7621.spi;
else version (QualcommQup)
    public import urt.driver.qualcomm.spi;
else version (BL618)
    public import urt.driver.bl_common.spi;
else version (BL808_M0)
    public import urt.driver.bl_common.spi;
else
{
    enum uint num_spi = 0;
    uint spi_count() nothrow @nogc => 0;
}

nothrow @nogc:


enum SpiMode : ubyte
{
    mode0,  // CPOL=0 CPHA=0
    mode1,  // CPOL=0 CPHA=1
    mode2,  // CPOL=1 CPHA=0
    mode3,  // CPOL=1 CPHA=1
}

enum SpiError : ubyte
{
    none,
    bus,
}

enum SpiCallbackContext : ubyte
{
    thread,
    interrupt,
}

enum SpiOperationState : uint
{
    idle,
    pending,
    complete,
    cancelled,
    error,
}

struct SpiBusConfig
{
    uint frequency = 1_000_000;
    SpiMode mode;
    ubyte sck_gpio = ubyte.max;
    ubyte mosi_gpio = ubyte.max;
    ubyte miso_gpio = ubyte.max;
    ubyte cs_gpio = ubyte.max;
    ubyte cs_line = ubyte.max;
}

struct SpiTransfer
{
    // The operation and both buffers must remain alive and unmoved until completion. The write buffer must not be modified while pending.
    const(void)[] write_data;
    void[] read_data;
    bool duplex;
}

struct SpiOperation
{
nothrow @nogc:
    // Completion is published and the callback runs immediately in the backend's completion context, which is the completion interrupt on backends that
    // have one. Such a callback must be @critical and must not block, allocate, or resubmit; spi_submit needs thread context and rejects an interrupt
    // caller. The receiver marshals anything else out. An interrupt callback returns whether the platform should yield to a thread it woke; thread-context
    // backends ignore the result. Other threads must first observe is_done, which performs an acquire load, before reading the result or reusing the
    // operation, its buffers, or its bus. Completion state is published and bus ownership is released before the callback begins.
    alias Callback = bool function(ref SpiOperation operation, SpiCallbackContext context) nothrow @nogc;

    void* user_data;
    Callback callback;

    @critical SpiOperationState state() const
        => cast(SpiOperationState)atomicLoad!(MemoryOrder.acquire)(_state);

    SpiError error() const
    {
        assert(state != SpiOperationState.pending);
        return _error;
    }

    @critical bool is_pending() const
        => state == SpiOperationState.pending;

    bool is_done() const
        => state >= SpiOperationState.complete;

    void reset()
    {
        assert(state != SpiOperationState.pending);
        assert(_bus is null);
        _error = SpiError.none;
        atomicStore!(MemoryOrder.release)(_state, SpiOperationState.idle);
    }

private:
    shared uint _state;
    SpiError _error;
    SpiBus* _bus;
}

struct SpiBus
{
nothrow @nogc:
    ubyte port = ubyte.max;
    void* driver_data;

private:
    SpiOperation* _operation;
}

bool is_open(ref const SpiBus bus)
{
    return bus.port != ubyte.max;
}

Result spi_open(ref SpiBus bus, ubyte port, ref const SpiBusConfig config)
{
    static if (num_spi == 0)
        return InternalResult.unsupported;
    else
    {
        if (port >= spi_count() || !config_valid(config))
            return InternalResult.invalid_parameter;
        if (bus.is_open)
            return InternalResult.already_exists;
        if (!spi_hw_open(bus, port, config))
            return InternalResult.failed;
        bus.port = port;
        return Result.success;
    }
}

void spi_close(ref SpiBus bus)
{
    assert(bus._operation is null, "an SPI bus cannot close while an operation is pending");
    if (bus._operation !is null)
        return;

    static if (num_spi != 0)
    {
        if (bus.is_open)
            spi_hw_close(bus);
    }
    bus.port = ubyte.max;
    bus.driver_data = null;
}

Result spi_submit(ref SpiBus bus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    static if (num_spi == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || operation.state != SpiOperationState.idle || bus._operation !is null || !transfer_valid(transfer, spi_max_transfer))
            return InternalResult.invalid_parameter;

        operation._error = SpiError.none;
        operation._bus = &bus;
        bus._operation = &operation;
        atomicStore!(MemoryOrder.release)(operation._state, SpiOperationState.pending);
        Result result = spi_hw_submit(bus, operation, transfer);
        if (!result)
        {
            bus._operation = null;
            operation._bus = null;
            operation._error = SpiError.bus;
            atomicStore!(MemoryOrder.release)(operation._state, SpiOperationState.idle);
        }
        return result;
    }
}

Result spi_cancel(ref SpiBus bus, ref SpiOperation operation)
{
    static if (num_spi == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || !operation.is_pending || operation._bus !is &bus)
            return InternalResult.invalid_parameter;
        return spi_hw_cancel(bus, operation);
    }
}

Result spi_suspend(ref SpiBus bus)
{
    static if (num_spi == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || bus._operation !is null)
            return InternalResult.invalid_parameter;
        return spi_hw_suspend(bus);
    }
}

Result spi_resume(ref SpiBus bus)
{
    static if (num_spi == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || bus._operation !is null)
            return InternalResult.invalid_parameter;
        return spi_hw_resume(bus);
    }
}

@critical package bool spi_complete(ref SpiOperation operation, SpiError error, SpiCallbackContext context)
{
    SpiOperationState state = error == SpiError.none ? SpiOperationState.complete : SpiOperationState.error;
    return spi_complete(operation, state, error, context);
}

@critical package bool spi_complete(ref SpiOperation operation, SpiOperationState completion_state, SpiError error, SpiCallbackContext context)
{
    if (!operation.is_pending)
        return false;
    critical_assert(completion_state == SpiOperationState.complete || completion_state == SpiOperationState.cancelled || completion_state == SpiOperationState.error);

    SpiBus* bus = operation._bus;
    critical_assert(bus !is null && bus._operation is &operation);
    if (bus !is null && bus._operation is &operation)
        bus._operation = null;
    operation._bus = null;
    operation._error = error;
    atomicStore!(MemoryOrder.release)(operation._state, completion_state);
    return operation.callback ? operation.callback(operation, context) : false;
}


unittest
{
    static assert(is(typeof(num_spi) == uint));
    spi_count();

    // Mode encoding is load-bearing: backends pass the ordinal straight through as CPOL/CPHA.
    static assert(SpiMode.mode0 == 0);
    static assert(SpiMode.mode3 == 3);

    SpiBus bus;
    SpiOperation operation;
    bus._operation = &operation;
    operation._bus = &bus;
    atomicStore!(MemoryOrder.release)(operation._state, SpiOperationState.pending);

    assert(!spi_complete(operation, SpiError.bus, SpiCallbackContext.thread));
    assert(operation.state == SpiOperationState.error);
    assert(operation.error == SpiError.bus);
    assert(operation._bus is null);
    assert(bus._operation is null);
    assert(!spi_complete(operation, SpiError.none, SpiCallbackContext.thread));

    operation.reset();
    bus._operation = &operation;
    operation._bus = &bus;
    atomicStore!(MemoryOrder.release)(operation._state, SpiOperationState.pending);
    assert(!spi_complete(operation, SpiOperationState.cancelled, SpiError.none, SpiCallbackContext.thread));
    assert(operation.state == SpiOperationState.cancelled);

    SpiBusConfig config;
    assert(config_valid(config));
    config.cs_gpio = 5;
    assert(config_valid(config));
    config.cs_line = 0;
    assert(!config_valid(config));
    config.cs_gpio = ubyte.max;
    assert(config_valid(config));
    config.frequency = 0;
    assert(!config_valid(config));

    ubyte[8] tx, rx;
    SpiTransfer transfer;
    assert(!transfer_valid(transfer, 8));
    transfer.write_data = tx[];
    transfer.read_data = rx[0 .. 4];
    assert(transfer_valid(transfer, 8));
    transfer.duplex = true;
    assert(!transfer_valid(transfer, 8));
    transfer.read_data = rx[];
    assert(transfer_valid(transfer, 8));
    assert(!transfer_valid(transfer, 7));
    transfer.duplex = false;
    transfer.write_data = null;
    assert(transfer_valid(transfer, 8));
    assert(!transfer_valid(transfer, 7));
}


private:

bool config_valid(ref const SpiBusConfig config)
    => config.frequency != 0 && (config.cs_gpio == ubyte.max || config.cs_line == ubyte.max);

bool transfer_valid(ref const SpiTransfer transfer, size_t max_transfer)
{
    immutable write = transfer.write_data.length, read = transfer.read_data.length;
    return (write || read) && write <= max_transfer && read <= max_transfer && (!transfer.duplex || write == read);
}
