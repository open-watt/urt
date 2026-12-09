module urt.driver.bk7231.ota;

version (BK7231N):

import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : FlashPartition, FlashUse, find_flash_partition, flash_erase, flash_program;
import urt.driver.ota : ota_activation_unknown;
import urt.mem : memcpy;

nothrow @nogc:

bool ota_supported()
{
    FlashPartition partition;
    return find_flash_partition(FlashUse.update, partition) && partition.address == ota_start && partition.size == ota_size;
}

size_t ota_partition_size()
    => download_capacity;

int ota_begin(size_t image_size, ref uint handle)
{
    handle = 0;
    if (transfer.total || image_size <= header_size || image_size > download_capacity || !ota_supported())
        return -1;
    // An old header must disappear before any new payload can reach flash.
    if (!flash_erase(ota_partition, 0, sector_size))
        return -1;
    transfer = Transfer.init;
    transfer.total = image_size;
    handle = 1;
    return 0;
}

int ota_write(uint handle, const(ubyte)[] data)
{
    if (handle != 1 || !transfer.total || data.length > transfer.total - transfer.received)
        return -1;
    if (transfer.received < header_size)
    {
        size_t count = header_size - transfer.received;
        if (count > data.length)
            count = data.length;
        memcpy(transfer.header.ptr + transfer.received, data.ptr, count);
        transfer.received += count;
        data = data[count .. $];
        if (transfer.received == header_size && !valid_header())
            return -1;
    }

    while (data.length)
    {
        size_t offset = transfer.received;
        size_t room = sector_size - offset % sector_size;
        size_t count = data.length < room ? data.length : room;
        if (room == sector_size && !flash_erase(ota_partition, offset, sector_size))
            return -1;
        if (!flash_program(ota_partition, offset, data[0 .. count]))
            return -1;
        transfer.crc = calculate_crc!(Algorithm.crc32_iso_hdlc)(data[0 .. count], transfer.crc);
        transfer.received += count;
        data = data[count .. $];
    }
    return 0;
}

int ota_end(uint handle)
{
    if (handle != 1 || !transfer.total)
        return -1;
    scope (exit) transfer.total = 0;
    if (transfer.received != transfer.total || !valid_header() || transfer.crc != header_u32(76))
        return -1;
    // Publish the validated header only after the full payload is durable.
    if (flash_program(ota_partition, 0, transfer.header[]))
        return 0;
    // A readback or protection error can occur after the bootable header was written.
    return flash_erase(ota_partition, 0, sector_size) ? -1 : ota_activation_unknown;
}

void ota_abort(uint handle)
{
    if (handle == 1)
        transfer.total = 0;
}

private:

enum ota_start = 0x12A000;
enum ota_size = 0xA6000;
enum sector_size = 4096;
enum header_size = 96;
enum download_capacity = ota_size - 0x8000;
enum application_capacity = 0x108700 - 96;

struct Transfer
{
    ubyte[header_size] header;
    size_t total, received;
    uint crc;
}

__gshared Transfer transfer;

// The bootloader takes the image from a fixed address, whatever the SDK's table says.
static immutable FlashPartition ota_partition = { address: ota_start, size: ota_size, erase_size: sector_size, program_size: 1, use: FlashUse.update };

uint header_u32(size_t offset)
{
    const(ubyte)* b = transfer.header.ptr + offset;
    return cast(uint)b[0] | cast(uint)b[1] << 8 | cast(uint)b[2] << 16 | cast(uint)b[3] << 24;
}

bool valid_header()
{
    // This checks the RBL container. The bootloader decrypts and inflates its payload.
    const(ubyte)* h = transfer.header.ptr;
    return header_u32(0) == 0x004C4252 && h[4] == 2 && h[5] == 1 &&
           header_u32(12) == 0x00707061 && header_u32(84) != 0 && header_u32(84) <= application_capacity &&
           header_u32(88) == transfer.total - header_size && !(header_u32(88) & 15) &&
           calculate_crc!(Algorithm.crc32_iso_hdlc)(transfer.header[0 .. 92]) == header_u32(92);
}
