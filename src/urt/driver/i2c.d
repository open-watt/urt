module urt.driver.i2c;

import urt.atomic;
import urt.attribute : critical;
import urt.exception : critical_assert;
import urt.result : Result, InternalResult;
import urt.time;

// num_i2c is a compile-time upper bound used to remove unsupported backends. i2c_count() returns the actual number of usable controllers.
version (Espressif)
    public import urt.driver.esp32.i2c;
else version (MT7621)
    public import urt.driver.mt7621.i2c;
else version (Beken)
    public import urt.driver.bk7231.i2c;
else version (STM32F7)
    public import urt.driver.stm32.i2c;
else version (STM32H7)
    public import urt.driver.stm32.i2c;
else version (BL618)
    public import urt.driver.bl_common.i2c;
else version (BL808_M0)
    public import urt.driver.bl_common.i2c;
else
{
    enum uint num_i2c = 0;
    enum bool has_i2c_cancel = false;
    uint i2c_count() nothrow @nogc => 0;
}

nothrow @nogc:


enum I2cAddressMode : ubyte
{
    seven_bit,
    ten_bit,
}

enum I2cError : ubyte
{
    none,
    nack,
    timeout,
    arbitration_lost,
    bus,
}

enum I2cCallbackContext : ubyte
{
    thread,
    interrupt,
}

enum I2cOperationState : uint
{
    idle,
    pending,
    complete,
    cancelled,
    error,
}

// Both pins unset selects the controller's own pins. Opening the bus, a timeout and a cancel clock out a slave holding SDA and issue a STOP.
struct I2cBusConfig
{
    uint frequency = 100_000;
    ubyte sda_gpio = ubyte.max;
    ubyte scl_gpio = ubyte.max;
    bool internal_pullups;
}

struct I2cTransfer
{
    // The operation and buffers stay alive, unmoved and unwritten until completion. A write and a read are joined by a repeated start, or refused.
    ushort address;
    I2cAddressMode address_mode;
    const(void)[] write_data;
    void[] read_data;
    Duration timeout = 100.msecs;
}

struct I2cOperation
{
nothrow @nogc:
    // Runs once completion is published and the bus released, in the completion context: in an ISR it is @critical, never blocks, allocates or resubmits, and returns whether to yield. Other threads observe is_done first.
    alias Callback = bool function(ref I2cOperation operation, I2cCallbackContext context) nothrow @nogc;

    void* user_data;
    Callback callback;

    @critical I2cOperationState state() const
        => cast(I2cOperationState)atomicLoad!(MemoryOrder.acquire)(_state);

    I2cError error() const
    {
        assert(state != I2cOperationState.pending);
        return _error;
    }

    pragma(inline, true) bool write_acked() const
    {
        assert(state != I2cOperationState.pending);
        static if (has_i2c_cancel)
            return _write_acked;
        else
            return state == I2cOperationState.complete;
    }

    @critical bool is_pending() const
        => state == I2cOperationState.pending;

    bool is_done() const
        => state >= I2cOperationState.complete;

    void reset()
    {
        assert(state != I2cOperationState.pending);
        assert(_bus is null);
        _error = I2cError.none;
        static if (has_i2c_cancel)
            _write_acked = false;
        atomicStore!(MemoryOrder.release)(_state, I2cOperationState.idle);
    }

private:
    shared uint _state;
    I2cError _error;
    bool _write_acked;
    I2cBus* _bus;
}

struct I2cBus
{
nothrow @nogc:
    ubyte port = ubyte.max;
    void* driver_data;
    uint frequency;

private:
    I2cOperation* _operation;
}

void i2c_init()
{
    static if (__traits(compiles, i2c_hw_init()))
        i2c_hw_init();
}

bool is_open(ref const I2cBus bus)
{
    return bus.port != ubyte.max;
}

Result i2c_open(ref I2cBus bus, ubyte port, ref const I2cBusConfig config)
{
    static if (num_i2c == 0)
        return InternalResult.unsupported;
    else
    {
        if (port >= i2c_count() || config.frequency == 0 || !pins_valid(config))
            return InternalResult.invalid_parameter;
        if (bus.is_open || (_open_ports & (1u << port)))
            return InternalResult.already_exists;
        if (!i2c_hw_open(bus, port, config))
            return InternalResult.failed;
        _open_ports |= 1u << port;
        bus.port = port;
        bus.frequency = config.frequency;
        return Result.success;
    }
}

// Never from a completion callback: on ESP that runs on the bus's worker task, which close waits for.
void i2c_close(ref I2cBus bus)
{
    assert(bus._operation is null, "an I2C bus cannot close while an operation is pending");
    if (bus._operation !is null)
        return;

    static if (num_i2c != 0)
    {
        if (bus.is_open)
        {
            i2c_hw_close(bus);
            _open_ports &= ~(1u << bus.port);
        }
    }
    bus.port = ubyte.max;
    bus.driver_data = null;
    bus.frequency = 0;
}

Result i2c_submit(ref I2cBus bus, ref I2cOperation operation, ref const I2cTransfer transfer)
{
    static if (num_i2c == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || operation.state != I2cOperationState.idle || bus._operation !is null ||
            (transfer.write_data.length == 0 && transfer.read_data.length == 0) || transfer.timeout <= Duration.zero)
            return InternalResult.invalid_parameter;

        final switch (transfer.address_mode)
        {
            case I2cAddressMode.seven_bit:
                if (transfer.address > 0x7F)
                    return InternalResult.invalid_parameter;
                break;
            case I2cAddressMode.ten_bit:
                if (transfer.address > 0x3FF)
                    return InternalResult.invalid_parameter;
                break;
        }

        operation._error = I2cError.none;
        operation._bus = &bus;
        bus._operation = &operation;
        atomicStore!(MemoryOrder.release)(operation._state, I2cOperationState.pending);
        Result result = i2c_hw_submit(bus, operation, transfer);
        if (!result)
        {
            bus._operation = null;
            operation._bus = null;
            operation._error = I2cError.bus;
            atomicStore!(MemoryOrder.release)(operation._state, I2cOperationState.idle);
        }
        return result;
    }
}

Result i2c_cancel(ref I2cBus bus, ref I2cOperation operation)
{
    static if (num_i2c == 0)
        return InternalResult.unsupported;
    else
    {
        if (!bus.is_open || !operation.is_pending || operation._bus !is &bus)
            return InternalResult.invalid_parameter;
        return i2c_hw_cancel(bus, operation);
    }
}

@critical package bool i2c_complete(ref I2cOperation operation, I2cError error, I2cCallbackContext context, bool write_acked = false, bool cancelled = false)
{
    if (!operation.is_pending)
        return false;
    immutable completion_state = cancelled ? I2cOperationState.cancelled : error == I2cError.none ? I2cOperationState.complete : I2cOperationState.error;

    I2cBus* bus = operation._bus;
    critical_assert(bus !is null && bus._operation is &operation);
    if (bus !is null && bus._operation is &operation)
        bus._operation = null;
    operation._bus = null;
    operation._error = error;
    static if (has_i2c_cancel)
        operation._write_acked = write_acked || completion_state == I2cOperationState.complete;
    atomicStore!(MemoryOrder.release)(operation._state, completion_state);
    return operation.callback ? operation.callback(operation, context) : false;
}

package bool i2c_clear_bus(alias pull_low, alias level)(uint sda, uint scl, Duration half)
{
    // One stretch budget across the pulses and the STOP bounds the latency of a recovery in interrupt context.
    immutable stretch_deadline = getTime() + 1.msecs;
    void hold()
    {
        immutable edge = getTime() + half;
        while (getTime() < edge)
        {}
    }

    bool release_scl()
    {
        pull_low(scl, false);
        while (!level(scl))
        {
            if (getTime() >= stretch_deadline)
                return false;
        }
        hold();
        return true;
    }

    pull_low(sda, false);
    if (!release_scl())
        return false;
    for (uint i = 0; i < 9 && !level(sda); ++i)
    {
        pull_low(scl, true);
        hold();
        if (!release_scl())
            return false;
    }
    pull_low(scl, true);
    hold();
    pull_low(sda, true);
    hold();
    immutable bool stopped = release_scl();
    pull_low(sda, false);
    hold();
    return stopped && level(scl) && level(sda);
}


private:

static if (num_i2c != 0)
{
    static assert(num_i2c <= 32);
    __gshared uint _open_ports;
}

bool pins_valid(ref const I2cBusConfig config)
{
    if (config.sda_gpio == ubyte.max || config.scl_gpio == ubyte.max)
        return config.sda_gpio == config.scl_gpio;
    return config.sda_gpio != config.scl_gpio;
}


unittest
{
    static assert(is(typeof(num_i2c) == uint));
    i2c_count();

    I2cBus bus;
    I2cOperation operation;
    bus._operation = &operation;
    operation._bus = &bus;
    atomicStore!(MemoryOrder.release)(operation._state, I2cOperationState.pending);

    assert(!i2c_complete(operation, I2cError.nack, I2cCallbackContext.thread));
    assert(operation.state == I2cOperationState.error);
    assert(operation.error == I2cError.nack);
    assert(!operation.write_acked);
    assert(operation._bus is null);
    assert(bus._operation is null);
    assert(!i2c_complete(operation, I2cError.none, I2cCallbackContext.thread));

    operation.reset();
    bus._operation = &operation;
    operation._bus = &bus;
    atomicStore!(MemoryOrder.release)(operation._state, I2cOperationState.pending);
    assert(!i2c_complete(operation, I2cError.none, I2cCallbackContext.thread, true, true));
    assert(operation.state == I2cOperationState.cancelled);
    assert(operation.write_acked == has_i2c_cancel);

    assert(pins_valid(I2cBusConfig()));
    assert(pins_valid(I2cBusConfig(100_000, 3, 4)));
    assert(!pins_valid(I2cBusConfig(100_000, 3, ubyte.max)));
    assert(!pins_valid(I2cBusConfig(100_000, ubyte.max, 4)));
    assert(!pins_valid(I2cBusConfig(100_000, 3, 3)));

    // A backend nominates a bus it accepts as `test_i2c_config` for this to run on its hardware.
    static if (num_i2c != 0 && __traits(compiles, test_i2c_config))
    {
        I2cBus a, b;
        assert(i2c_open(a, 0, test_i2c_config));
        assert(!i2c_open(b, 0, test_i2c_config) && !b.is_open, "a second handle opened an owned controller");
        i2c_close(a);
        assert(i2c_open(b, 0, test_i2c_config), "the controller did not come back after close");
        i2c_close(b);
        assert(_open_ports == 0);
    }
}
