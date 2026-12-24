// SD/MMC host controller. The host issues one command at a time, collects its response, and moves its data blocks; the
// card protocol (identification, addressing, block commands) belongs to the caller. The bus opens in 1-bit mode at
// config.frequency with the clock running, so the caller owes the card its power-up delay before CMD0.
//
// CMD18 and CMD25 are open-ended: the host ends their data phase with CMD12 before completing. A write completes once
// the card has taken the data and may still be programming it; the caller polls CMD13 before its next data command.
// Card-detect and write-protect are plain GPIOs, read by this module. While the host is open, on_card_change receives the
// settled card-detect state after open and each change after that once the pin has been still for card_debounce; it may
// be called from interrupt context, and needs a platform with event links (num_links) and an interrupt-armable one-shot
// (has_isr_oneshot).
//
// A backend that exports sdmmc_card_sense_gpio can instead sense the pull-up inside the card, on DAT3, when cd_gpio names
// that pin. The board must fit no pull-up of its own there, and ACMD42 must leave the card's connected. The state is
// unknown after open, then follows two equal samples taken 100 ms apart while the bus is idle. cd_active_high has no
// effect.
//
// num_sdmmc is a compile-time upper bound used to remove unsupported backends. sdmmc_count() returns the actual number
// of usable hosts. sdmmc_buffer_alignment is the alignment every data buffer needs; see SdmmcCommand.
//
// Each backend exports:
//   uint sdmmc_count();
//   bool sdmmc_hw_open(ref SdmmcHost, uint port, ref const SdmmcHostConfig);
//   void sdmmc_hw_close(ref SdmmcHost);
//   Result sdmmc_hw_set_clock(ref SdmmcHost, uint frequency);
//   Result sdmmc_hw_set_bus_width(ref SdmmcHost, SdmmcBusWidth);
//   Result sdmmc_hw_submit(ref SdmmcHost, ref SdmmcOperation, ref const SdmmcCommand);
// and optionally:
//   enum ubyte sdmmc_card_sense_gpio;
//   SdmmcCardDetect sdmmc_hw_sensed_card();

module urt.driver.sdmmc;

import urt.atomic;
import urt.result : Result, InternalResult;
import urt.time;

version (Espressif)
    public import urt.driver.esp32.sdmmc;
else version (STM32)
    public import urt.driver.stm32.sdmmc;
else version (BL618)
    public import urt.driver.bl_common.sdmmc;
else
{
    enum uint num_sdmmc = 0;
    enum size_t sdmmc_buffer_alignment = 1;
    uint sdmmc_count() nothrow @nogc => 0;
}

nothrow @nogc:


enum SdmmcBusWidth : ubyte
{
    one = 1,
    four = 4,
    eight = 8,
}

enum SdmmcResponse : ubyte
{
    none,
    r1,
    r1b,
    r2,
    r3,
    r6,
    r7,
}

enum SdmmcError : ubyte
{
    none,
    timeout,
    crc,
    bus,
}

enum SdmmcCallbackContext : ubyte
{
    thread,
    interrupt,
}

enum SdmmcOperationState : uint
{
    idle,
    pending,
    complete,
    error,
}

enum SdmmcCardDetect : ubyte
{
    unknown,
    absent,
    present,
}

alias SdmmcCardChange = void function(SdmmcCardDetect state) nothrow @nogc;

enum Duration card_debounce = 30.msecs;

struct SdmmcHostConfig
{
    uint frequency = 400_000;
    // The lines wired to the card; the bus opens 1-bit wide and sdmmc_set_bus_width widens it up to this.
    SdmmcBusWidth bus_width = SdmmcBusWidth.one;
    ubyte clk_gpio = ubyte.max;
    ubyte cmd_gpio = ubyte.max;
    ubyte[8] data_gpio = ubyte.max;
    ubyte cd_gpio = ubyte.max;
    ubyte wp_gpio = ubyte.max;
    bool cd_active_high;
    bool wp_active_high;
    SdmmcCardChange on_card_change;
}

struct SdmmcCommand
{
    // The operation and the data buffer must remain alive and unmoved until completion; a write buffer must not be
    // modified while pending. At most one buffer is set, its length a whole number of blocks of block_size, a power of
    // two of at least 4. A buffer starts on sdmmc_buffer_alignment, and a read buffer rounded up to that alignment
    // shares no memory with anything else. Backends may require data buffers in DMA-capable RAM.
    const(void)[] write_data;
    void[] read_data;
    // Bounds the response, the wait for each data block, and any busy the card signals after it, each on its own. A block
    // that has started may finish. A backend that stops a transfer with CMD12 allows the same again for that.
    Duration timeout = 1.seconds;
    uint argument;
    ushort block_size;
    ubyte index;
    SdmmcResponse response;
}

struct SdmmcOperation
{
nothrow @nogc:
    // The callback runs in the backend's completion context, the controller interrupt on backends that have one. There
    // it must not block, allocate, or resubmit; the receiver marshals anything else out. An interrupt callback returns
    // whether the platform should yield to a thread it woke; thread-context backends ignore the result. Other threads
    // must first observe is_done, which performs an acquire load, before reading the result or reusing the operation,
    // its buffer, or its host. Completion state is published and host ownership is released before the callback begins.
    alias Callback = bool function(ref SdmmcOperation operation, SdmmcCallbackContext context) nothrow @nogc;

    void* user_data;
    Callback callback;

    SdmmcOperationState state() const
        => cast(SdmmcOperationState)atomicLoad!(MemoryOrder.acquire)(_state);

    SdmmcError error() const
    {
        assert(state != SdmmcOperationState.pending);
        return _error;
    }

    // Short responses carry their 32 status bits in word 0. R2 carries CID/CSD bits 0..127 least significant word
    // first, so register bit n is bit n % 32 of word n / 32; bits 0..7 (CRC7 and end bit) are unspecified.
    ref const(uint[4]) response() const return
    {
        assert(state != SdmmcOperationState.pending);
        return _response;
    }

    bool is_pending() const
        => state == SdmmcOperationState.pending;

    bool is_done() const
        => state >= SdmmcOperationState.complete;

    void reset()
    {
        assert(state != SdmmcOperationState.pending);
        assert(_host is null);
        _error = SdmmcError.none;
        atomicStore!(MemoryOrder.release)(_state, SdmmcOperationState.idle);
    }

private:
    shared uint _state;
    SdmmcError _error;
    uint[4] _response;
    SdmmcHost* _host;
}

struct SdmmcHost
{
nothrow @nogc:
    ubyte port = ubyte.max;
private:
    SdmmcBusWidth _bus_width;
    ubyte _cd_gpio = ubyte.max;
    ubyte _wp_gpio = ubyte.max;
    bool _cd_active_high;
    bool _wp_active_high;
public:
    void* driver_data;
private:
    SdmmcOperation* _operation;
}

bool is_open(ref const SdmmcHost host)
{
    return host.port != ubyte.max;
}

Result sdmmc_open(ref SdmmcHost host, ubyte port, ref const SdmmcHostConfig config)
{
    static if (num_sdmmc == 0)
        return InternalResult.unsupported;
    else
    {
        if (port >= sdmmc_count() || config.frequency == 0 || !valid_width(config.bus_width) || (config.on_card_change && config.cd_gpio == ubyte.max))
            return InternalResult.invalid_parameter;
        if (host.is_open)
            return InternalResult.already_exists;
        immutable bool sensed = senses_card(config.cd_gpio);
        static if (!can_watch_card)
        {
            if (config.on_card_change && !sensed)
                return InternalResult.unsupported;
        }
        if (!sdmmc_hw_open(host, port, config))
            return InternalResult.failed;
        host.port = port;
        host._bus_width = config.bus_width;
        host._cd_gpio = config.cd_gpio;
        host._wp_gpio = config.wp_gpio;
        host._cd_active_high = config.cd_active_high;
        host._wp_active_high = config.wp_active_high;
        if (config.cd_gpio != ubyte.max && !sensed)
            gpio_input_init(config.cd_gpio, config.cd_active_high ? Pull.none : Pull.up);
        if (config.wp_gpio != ubyte.max)
            gpio_input_init(config.wp_gpio, config.wp_active_high ? Pull.none : Pull.up);
        static if (can_watch_card)
        {
            if (config.on_card_change && !sensed)
            {
                Result result = watch_card(host, config.on_card_change);
                if (!result)
                {
                    sdmmc_close(host);
                    return result;
                }
            }
        }
        return Result.success;
    }
}

// Never from a completion callback: on ESP that runs on the host's worker task, which close waits for.
void sdmmc_close(ref SdmmcHost host)
{
    assert(host._operation is null, "an SD/MMC host cannot close while an operation is pending");

    static if (num_sdmmc != 0)
    {
        if (host.is_open)
        {
            static if (can_watch_card)
            {
                if (_watches[host.port].handler)
                    unwatch_card(_watches[host.port]);
            }
            sdmmc_hw_close(host);
            if (host._cd_gpio != ubyte.max)
                gpio_release(host._cd_gpio);
            if (host._wp_gpio != ubyte.max)
                gpio_release(host._wp_gpio);
        }
    }
    host.port = ubyte.max;
    host.driver_data = null;
    host._cd_gpio = ubyte.max;
    host._wp_gpio = ubyte.max;
}

Result sdmmc_set_clock(ref SdmmcHost host, uint frequency)
{
    static if (num_sdmmc == 0)
        return InternalResult.unsupported;
    else
    {
        if (!host.is_open || host._operation !is null || frequency == 0)
            return InternalResult.invalid_parameter;
        return sdmmc_hw_set_clock(host, frequency);
    }
}

Result sdmmc_set_bus_width(ref SdmmcHost host, SdmmcBusWidth width)
{
    static if (num_sdmmc == 0)
        return InternalResult.unsupported;
    else
    {
        if (!host.is_open || host._operation !is null || !valid_width(width) || width > host._bus_width)
            return InternalResult.invalid_parameter;
        return sdmmc_hw_set_bus_width(host, width);
    }
}

Result sdmmc_submit(ref SdmmcHost host, ref SdmmcOperation operation, ref const SdmmcCommand command)
{
    static if (num_sdmmc == 0)
        return InternalResult.unsupported;
    else
    {
        if (!host.is_open || operation.state != SdmmcOperationState.idle || host._operation !is null || !valid_command(command))
            return InternalResult.invalid_parameter;

        operation._error = SdmmcError.none;
        operation._response = 0;
        operation._host = &host;
        host._operation = &operation;
        atomicStore!(MemoryOrder.release)(operation._state, SdmmcOperationState.pending);
        Result result = sdmmc_hw_submit(host, operation, command);
        if (!result)
        {
            host._operation = null;
            operation._host = null;
            operation._error = SdmmcError.bus;
            atomicStore!(MemoryOrder.release)(operation._state, SdmmcOperationState.idle);
        }
        return result;
    }
}

SdmmcCardDetect sdmmc_card_detect(ref const SdmmcHost host)
{
    static if (num_sdmmc == 0)
        return SdmmcCardDetect.unknown;
    else
    {
        if (!host.is_open || host._cd_gpio == ubyte.max)
            return SdmmcCardDetect.unknown;
        static if (has_card_sense)
        {
            if (senses_card(host._cd_gpio))
                return sdmmc_hw_sensed_card();
        }
        return card_state(host._cd_gpio, host._cd_active_high);
    }
}

bool sdmmc_write_protected(ref const SdmmcHost host)
{
    static if (num_sdmmc == 0)
        return false;
    else
        return host.is_open && host._wp_gpio != ubyte.max && gpio_input_read(host._wp_gpio) == host._wp_active_high;
}

package bool sdmmc_complete(ref SdmmcOperation operation, SdmmcError error, ref const uint[4] response, SdmmcCallbackContext context)
{
    if (!operation.is_pending)
        return false;

    SdmmcHost* host = operation._host;
    assert(host !is null && host._operation is &operation);
    host._operation = null;
    operation._host = null;
    operation._error = error;
    operation._response = response;
    atomicStore!(MemoryOrder.release)(operation._state, error == SdmmcError.none ? SdmmcOperationState.complete : SdmmcOperationState.error);
    return operation.callback ? operation.callback(operation, context) : false;
}

package uint block_size_log2(ushort block_size)
{
    uint log2 = 0;
    while ((1u << log2) < block_size)
        ++log2;
    return log2;
}


private:

static if (num_sdmmc != 0)
{
    import urt.attribute : critical, isr_safe;
    import urt.driver.event : Link, LinkContext, gpio_event, isr_task, link_acquire, link_close, num_links;
    import urt.driver.gpio : GpioInterruptTrigger, GpioLine, Pull, gpio_input_init, gpio_input_read, gpio_release;
    import urt.driver.timer : IsrOneShot, has_isr_oneshot, isr_oneshot_arm, isr_oneshot_close, isr_oneshot_open;

    enum bool can_watch_card = has_isr_oneshot && num_links != 0;
    enum bool has_card_sense = is(typeof(sdmmc_card_sense_gpio));

    bool senses_card(ubyte gpio)
    {
        static if (has_card_sense)
            return gpio == sdmmc_card_sense_gpio;
        else
            return false;
    }

    SdmmcCardDetect card_state(ubyte gpio, bool active_high)
        => gpio_input_read(gpio) == active_high ? SdmmcCardDetect.present : SdmmcCardDetect.absent;
}
else
    enum bool can_watch_card = false;

static if (can_watch_card)
{
    struct CardWatch
    {
        IsrOneShot settle;
        SdmmcCardChange handler;
        Link link;
        ubyte gpio;
        bool active_high;
        SdmmcCardDetect last;
    }

    __gshared CardWatch[num_sdmmc] _watches;

    // The edge is armed before the first sample, which the settle timer takes once the pull-up has settled.
    Result watch_card(ref const SdmmcHost host, SdmmcCardChange handler)
    {
        CardWatch* watch = &_watches[host.port];
        watch.handler = handler;
        watch.gpio = host._cd_gpio;
        watch.active_high = host._cd_active_high;
        watch.last = SdmmcCardDetect.unknown;
        if (!isr_oneshot_open(watch.settle, &card_settled, watch))
            return InternalResult.failed;
        Result result = link_acquire(watch.link, gpio_event(GpioLine(0, watch.gpio), GpioInterruptTrigger.change), isr_task!card_edge(watch));
        if (result)
            isr_oneshot_arm(watch.settle, card_debounce);
        return result;
    }

    void unwatch_card(ref CardWatch watch)
    {
        link_close(watch.link);
        isr_oneshot_close(watch.settle);
        watch.handler = null;
    }

    @isr_safe @critical bool card_edge(void* context, LinkContext)
    {
        isr_oneshot_arm((cast(CardWatch*)context).settle, card_debounce);
        return false;
    }

    void card_settled(void* context)
    {
        CardWatch* watch = cast(CardWatch*)context;
        immutable SdmmcCardDetect state = card_state(watch.gpio, watch.active_high);
        if (state == watch.last)
            return;
        watch.last = state;
        watch.handler(state);
    }
}

bool valid_width(SdmmcBusWidth width)
    => width == SdmmcBusWidth.one || width == SdmmcBusWidth.four || width == SdmmcBusWidth.eight;

bool valid_command(ref const SdmmcCommand command)
{
    if (command.index > 63 || command.response > SdmmcResponse.max || command.timeout <= Duration.zero)
        return false;
    if (command.write_data.length && command.read_data.length)
        return false;
    immutable size_t length = command.write_data.length + command.read_data.length;
    if (length == 0)
        return true;
    const(void)* data = command.write_data.length ? command.write_data.ptr : command.read_data.ptr;
    return command.block_size >= 4 && (command.block_size & (command.block_size - 1)) == 0 && length % command.block_size == 0 &&
        cast(size_t)data % sdmmc_buffer_alignment == 0;
}


unittest
{
    static assert(is(typeof(num_sdmmc) == uint));
    sdmmc_count();

    assert(block_size_log2(1) == 0);
    assert(block_size_log2(8) == 3);
    assert(block_size_log2(512) == 9);

    SdmmcCommand command;
    command.index = 17;
    command.response = SdmmcResponse.r1;
    assert(valid_command(command));
    command.index = 64;
    assert(!valid_command(command));
    command.index = 17;

    align(128) ubyte[16] buffer;
    command.read_data = buffer[];
    assert(!valid_command(command));
    command.block_size = 8;
    assert(valid_command(command));
    command.block_size = 12;
    assert(!valid_command(command));
    command.block_size = 2;
    assert(!valid_command(command));
    command.block_size = 8;
    command.write_data = buffer[];
    assert(!valid_command(command));
    command.write_data = null;
    command.read_data = buffer[0 .. 12];
    assert(!valid_command(command));

    SdmmcHost host;
    SdmmcOperation operation;
    host._operation = &operation;
    operation._host = &host;
    atomicStore!(MemoryOrder.release)(operation._state, SdmmcOperationState.pending);

    immutable uint[4] response = [0x900, 1, 2, 3];
    assert(!sdmmc_complete(operation, SdmmcError.crc, response, SdmmcCallbackContext.thread));
    assert(operation.state == SdmmcOperationState.error);
    assert(operation.error == SdmmcError.crc);
    assert(operation.response == response);
    assert(operation._host is null);
    assert(host._operation is null);
    assert(!sdmmc_complete(operation, SdmmcError.none, response, SdmmcCallbackContext.thread));

    operation.reset();
    assert(operation.state == SdmmcOperationState.idle);
    assert(sdmmc_card_detect(host) == SdmmcCardDetect.unknown);
    assert(!sdmmc_write_protected(host));
}
