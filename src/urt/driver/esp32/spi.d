module urt.driver.esp32.spi;

import urt.attribute : critical;
import urt.driver.spi : SpiBus, SpiBusConfig, SpiCallbackContext, SpiError, SpiOperation, SpiTransfer, spi_complete;
import urt.result : Result, InternalResult;

nothrow @nogc:


// SPI1 drives the flash; only the general-purpose controllers are exposed. spi_count() returns the actual number for the active chip variant.
enum uint num_spi = 2;
enum size_t spi_max_transfer = 4096;

uint spi_count() => urt_spi_count();

bool spi_hw_open(ref SpiBus bus, uint port, ref const SpiBusConfig config)
{
    if (config.sck_gpio == ubyte.max || (config.mosi_gpio == ubyte.max && config.miso_gpio == ubyte.max) || config.cs_line != ubyte.max)
        return false;
    bus.driver_data = urt_spi_open(port, config.sck_gpio, gpio_arg(config.mosi_gpio), gpio_arg(config.miso_gpio), gpio_arg(config.cs_gpio), config.frequency, config.mode, spi_max_transfer);
    return bus.driver_data !is null;
}

void spi_hw_close(ref SpiBus bus)
{
    if (bus.driver_data !is null)
        urt_spi_close(bus.driver_data);
}

Result spi_hw_submit(ref SpiBus bus, ref SpiOperation operation, ref const SpiTransfer transfer)
{
    int result = urt_spi_submit(bus.driver_data, transfer.write_data.ptr, transfer.write_data.length, cast(void*)transfer.read_data.ptr, transfer.read_data.length, transfer.duplex, &spi_operation_complete, &operation);
    return result == 0 ? Result.success : InternalResult.failed;
}

Result spi_hw_cancel(ref SpiBus, ref SpiOperation)
{
    return InternalResult.unsupported;
}

Result spi_hw_suspend(ref SpiBus bus)
{
    return urt_spi_suspend(bus.driver_data) == 0 ? Result.success : InternalResult.failed;
}

Result spi_hw_resume(ref SpiBus bus)
{
    return urt_spi_resume(bus.driver_data) == 0 ? Result.success : InternalResult.failed;
}

private:

extern(C) alias SpiCompletion = bool function(void*, int);

int gpio_arg(ubyte gpio)
    => gpio == ubyte.max ? -1 : gpio;

@critical extern(C) bool spi_operation_complete(void* context, int result)
{
    return spi_complete(*cast(SpiOperation*)context, result == 0 ? SpiError.none : SpiError.bus, SpiCallbackContext.interrupt);
}

extern(C)
{
    uint urt_spi_count();
    void* urt_spi_open(uint port, int sck_gpio, int mosi_gpio, int miso_gpio, int cs_gpio, uint frequency, ubyte mode, size_t max_transfer);
    void urt_spi_close(void* bus);
    int urt_spi_submit(void* bus, const(void)* write_data, size_t write_length, void* read_data, size_t read_length, bool duplex, SpiCompletion callback, void* callback_context);
    int urt_spi_suspend(void* bus);
    int urt_spi_resume(void* bus);
}
