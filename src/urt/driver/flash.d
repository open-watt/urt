// The platform's flash device, addressed through the partitions its platform describes.
module urt.driver.flash;

nothrow @nogc:


enum FlashUse : ubyte
{
    other,
    bootloader,
    application,
    update,
    filesystem,
}

enum FlashAttributes : ubyte
{
    none = 0,
    encrypted = 1,
    read_only = 2,
}

struct FlashPartition
{
nothrow @nogc:
    uint address;
    uint size;
    uint erase_size;
    char[16] label = 0;
    ushort program_size;
    FlashUse use;
    FlashAttributes attributes;

    const(char)[] name() const
    {
        size_t length = 0;
        while (length < label.length && label[length])
            ++length;
        return label[0 .. length];
    }

package(urt):
    void name(const(char)[] value)
    {
        immutable length = value.length < label.length ? value.length : label.length;
        label[0 .. length] = value[0 .. length];
    }
}

version (Espressif)
    private import port = urt.driver.esp32.flash;
else version (BK7238)
    private import port = urt.driver.bk7231.native_flash;
else version (Beken)
    private import port = urt.driver.bk7231.flash;
else version (BL808_M0)
    private import port = urt.driver.bl_common.flash;
else version (BL618)
    private import port = urt.driver.bl_common.flash;
else version (RP2350)
    private import port = urt.driver.rp2350.flash;
else version (STM32)
    private import port = urt.driver.stm32.flash;
else version (BK7258)
    private import port = urt.driver.bk7258.flash;
else version (AmebaD)
    private import port = urt.driver.ameba.flash;
else version (Embedded)
    version = NoFlash;
else
    version = RamFlash;

version (NoFlash)
    enum bool has_flash = false;
else
    enum bool has_flash = true;

static if (has_flash):

bool flash_partition(size_t index, out FlashPartition partition)
    => port.partition(index, partition);

bool find_flash_partition(FlashUse use, out FlashPartition partition)
{
    for (size_t i = 0; port.partition(i, partition); ++i)
    {
        if (partition.use == use)
            return true;
    }
    return false;
}

bool find_flash_partition(const(char)[] name, out FlashPartition partition)
{
    for (size_t i = 0; port.partition(i, partition); ++i)
    {
        if (partition.name == name)
            return true;
    }
    return false;
}

bool flash_read(ref const FlashPartition partition, size_t offset, ubyte[] buffer)
    => spans(partition, offset, buffer.length) && port.read(partition.address + cast(uint)offset, buffer);

// The range must be erased. Where program_size is 1 a program only clears bits; a larger unit is programmed once.
bool flash_program(ref const FlashPartition partition, size_t offset, const(ubyte)[] data)
    => spans(partition, offset, data.length) && (offset | data.length) % partition.program_size == 0 && port.program(partition.address + cast(uint)offset, data);

bool flash_erase(ref const FlashPartition partition, size_t offset, size_t length)
    => spans(partition, offset, length) && (offset | length) % partition.erase_size == 0 && port.erase(partition.address + cast(uint)offset, cast(uint)length);

version (RamFlash)
{
    // A NOR device in host memory for tests, presented as one filesystem partition.
    void set_ram_flash(ubyte[] image, uint erase_size)
    {
        port.image = image;
        port.erase_size = erase_size;
    }
}


private:

bool spans(ref const FlashPartition partition, size_t offset, size_t length)
    => offset <= partition.size && length <= partition.size - offset;

version (RamFlash)
{
    struct port
    {
    static nothrow @nogc:
        __gshared ubyte[] image;
        __gshared uint erase_size;

        bool partition(size_t index, out FlashPartition partition)
        {
            if (index || !image.length)
                return false;
            partition.size = cast(uint)image.length;
            partition.erase_size = erase_size;
            partition.program_size = 1;
            partition.name = "ram";
            partition.use = FlashUse.filesystem;
            return true;
        }

        bool read(uint address, ubyte[] buffer)
        {
            buffer[] = image[address .. address + buffer.length];
            return true;
        }

        bool program(uint address, const(ubyte)[] data)
        {
            image[address .. address + data.length] &= data[];
            return true;
        }

        bool erase(uint address, uint length)
        {
            image[address .. address + length] = 0xFF;
            return true;
        }
    }

    unittest
    {
        ubyte[8192] image;
        set_ram_flash(image[], 4096);
        scope (exit) set_ram_flash(null, 0);

        FlashPartition partition;
        assert(find_flash_partition(FlashUse.filesystem, partition) && partition.name == "ram" && partition.size == 8192);
        assert(find_flash_partition("ram", partition) && !find_flash_partition("rom", partition));
        assert(!flash_partition(1, partition));

        assert(flash_partition(0, partition) && flash_erase(partition, 0, 8192));
        assert(!flash_erase(partition, 1, 4096) && !flash_erase(partition, 4096, 8192));

        immutable ubyte[4] data = [0x0F, 0xF0, 0x55, 0xAA];
        ubyte[4] back;
        assert(flash_program(partition, 4094, data[]) && flash_read(partition, 4094, back[]) && back == data);
        immutable ubyte[4] more = [0xF0, 0xFF, 0x0F, 0xFF];
        assert(flash_program(partition, 4094, more[]) && flash_read(partition, 4094, back[]));
        assert(back == [0x00, 0xF0, 0x05, 0xAA]);
        assert(!flash_read(partition, 8190, back[]) && !flash_program(partition, 8192, more[0 .. 1]));

        assert(flash_erase(partition, 4096, 4096) && flash_read(partition, 4094, back[]));
        assert(back == [0x00, 0xF0, 0xFF, 0xFF]);
    }
}
