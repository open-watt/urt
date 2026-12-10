// SDMMC host slots over ESP-IDF's host layer. Each open slot has a worker task that runs the blocking
// sdmmc_host_do_transaction, so completion arrives in thread context. sdmmc_count() is 0 unless the application's IDF
// build requires esp_driver_sdmmc. The classic ESP32 routes its slots through IO_MUX only and takes no pins, as does the
// P4's slot 0 when given none; the S3 and the P4's slot 1 route through the GPIO matrix and need every pin of the wired
// width.
module urt.driver.esp32.sdmmc;

import urt.driver.sdmmc : SdmmcBusWidth, SdmmcCallbackContext, SdmmcCommand, SdmmcError, SdmmcHost, SdmmcHostConfig, SdmmcOperation, sdmmc_complete;
import urt.result : Result, InternalResult;

nothrow @nogc:


version (ESP32)         enum uint num_sdmmc = 2;
else version (ESP32_S3) enum uint num_sdmmc = 2;
else version (ESP32_P4) enum uint num_sdmmc = 2;
else                    enum uint num_sdmmc = 0;

// IDF's DMA wants word-aligned internal RAM; the P4 caches its RAM, so buffers there take whole L2 cache lines.
version (ESP32_P4) enum size_t sdmmc_buffer_alignment = 128;
else               enum size_t sdmmc_buffer_alignment = 4;

uint sdmmc_count()
{
    static if (num_sdmmc == 0)
        return 0;
    else
        return urt_sdmmc_count();
}

static if (num_sdmmc != 0):

bool sdmmc_hw_open(ref SdmmcHost host, uint port, ref const SdmmcHostConfig config)
{
    if (gpio_matrix_slot(port))
    {
        if (config.clk_gpio == ubyte.max || config.cmd_gpio == ubyte.max)
            return false;
        foreach (gpio; config.data_gpio[0 .. config.bus_width])
        {
            if (gpio == ubyte.max)
                return false;
        }
    }
    int[10] pins = void;
    pins[0] = gpio_arg(config.clk_gpio);
    pins[1] = gpio_arg(config.cmd_gpio);
    foreach (i, gpio; config.data_gpio)
        pins[2 + i] = i < config.bus_width ? gpio_arg(gpio) : -1;
    host.driver_data = urt_sdmmc_open(port, config.bus_width, config.frequency, pins.ptr);
    return host.driver_data !is null;
}

void sdmmc_hw_close(ref SdmmcHost host)
{
    urt_sdmmc_close(host.driver_data);
}

Result sdmmc_hw_set_clock(ref SdmmcHost host, uint frequency)
    => urt_sdmmc_set_clock(host.driver_data, frequency) == 0 ? Result.success : InternalResult.failed;

Result sdmmc_hw_set_bus_width(ref SdmmcHost host, SdmmcBusWidth width)
    => urt_sdmmc_set_bus_width(host.driver_data, width) == 0 ? Result.success : InternalResult.failed;

Result sdmmc_hw_submit(ref SdmmcHost host, ref SdmmcOperation operation, ref const SdmmcCommand command)
{
    immutable bool read = command.read_data.length != 0;
    immutable size_t length = command.write_data.length + command.read_data.length;
    // IDF waits out the whole data phase on one timeout, so the per-block bound is scaled by the block count.
    immutable ulong blocks = length ? length / command.block_size : 1;
    immutable ulong ms = command.timeout.as!"msecs" * blocks;
    immutable uint timeout_ms = ms > uint.max ? uint.max : cast(uint)ms;
    int result = urt_sdmmc_submit(host.driver_data, command.index, command.argument, command.response, read ? command.read_data.ptr : command.write_data.ptr,
        length, read, sdmmc_buffer_alignment, command.block_size, timeout_ms, &sdmmc_operation_complete,
        &operation);
    return result == 0 ? Result.success : InternalResult.failed;
}


private:

extern(C) alias SdmmcCompletion = bool function(void*, int, ref const uint[4]);

int gpio_arg(ubyte gpio)
    => gpio == ubyte.max ? -1 : gpio;

bool gpio_matrix_slot(uint port)
{
    version (ESP32_S3)
        return true;
    else version (ESP32_P4)
        return port == 1;
    else
        return false;
}

extern(C) bool sdmmc_operation_complete(void* context, int result, ref const uint[4] response)
{
    static immutable SdmmcError[4] errors = [ SdmmcError.none, SdmmcError.timeout, SdmmcError.crc, SdmmcError.bus ];
    return sdmmc_complete(*cast(SdmmcOperation*)context, errors[result & 3], response, SdmmcCallbackContext.thread);
}

extern(C)
{
    uint urt_sdmmc_count();
    void* urt_sdmmc_open(uint slot, ubyte width, uint frequency, const(int)* pins);
    void urt_sdmmc_close(void* context);
    int urt_sdmmc_set_clock(void* context, uint frequency);
    int urt_sdmmc_set_bus_width(void* context, ubyte width);
    int urt_sdmmc_submit(void* context, ubyte index, uint argument, ubyte response, const(void)* data, size_t length, bool read, size_t alignment,
        ushort block_size, uint timeout_ms, SdmmcCompletion callback, void* callback_context);
}
