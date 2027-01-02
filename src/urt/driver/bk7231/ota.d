module urt.driver.bk7231.ota;

version (BK7231N) version = BekenRBL;
version (BK7238) version = BekenRBL;
version (BK7239N) version = BekenRBL;
version (BekenRBL):

import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : FlashPartition, FlashUse, find_flash_partition, flash_erase, flash_program;
import urt.driver.ota : ota_activation_unknown;
import urt.mem : memcpy;

nothrow @nogc:

bool ota_supported()
{
    FlashPartition partition;
    version (BK7239N)
        return update_window(partition);
    else
        return find_flash_partition(FlashUse.update, partition) && partition.address == ota_start && partition.size == ota_size;
}

version (BK7239N)
{
    size_t ota_partition_size()
    {
        FlashPartition partition;
        return update_window(partition) ? partition.size : 0;
    }
}
else
{
    size_t ota_partition_size()
        => download_capacity;
}

int ota_begin(size_t image_size, ref uint handle)
{
    handle = 0;
    if (transfer.total || image_size <= header_size || image_size > ota_partition_size() || !ota_supported())
        return -1;
    // An old header must disappear before any new payload can reach flash.
    version (BK7231N)
    {
        if (!flash_erase(ota_partition, 0, sector_size))
            return -1;
    }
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
        if (transfer.received == header_size)
        {
            bool ready = valid_header();
            version (BK7231N) {}
            else
                ready = ready && flash_erase(ota_partition, 0, sector_size);
            if (!ready)
            {
                transfer.total = 0;
                return -1;
            }
        }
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

enum sector_size = 4096;
enum header_size = 96;
version (BK7238)
{
    import urt.driver.bk7231.native_flash : download, storage;
    enum ota_start = download;
    enum ota_size = storage - download;
    enum download_capacity = ota_size;
    enum application_capacity = 0x110000 - header_size;
    enum board_tag = "xh-wb3s\0";
}
else version (BK7239N)
{
    // The bootloader looks for an image here, and erases from the application's start up to here to install it.
    enum ota_start = 0x253000;
    enum application_capacity = (ota_start - 0x11000) / 34 * 32;
    enum board_tag = "bk7239n\0";
}
else
{
    enum ota_start = 0x12A000;
    enum ota_size = 0xA6000;
    enum download_capacity = ota_size;
    enum application_capacity = 0x108700 - header_size;
    enum board_tag = "\0\0\0\0\0\0\0\0";
}

struct Transfer
{
    ubyte[header_size] header;
    size_t total, received;
    uint crc;
}

__gshared Transfer transfer;

version (BK7239N)
{
    bool update_window(out FlashPartition partition)
        => find_flash_partition(FlashUse.update, partition) && partition.address == ota_start;

    FlashPartition ota_partition()
    {
        FlashPartition partition;
        update_window(partition);
        return partition;
    }
}
else
{
    // The bootloader takes the image from a fixed address, whatever the SDK's table says.
    static immutable FlashPartition ota_partition = { address: ota_start, size: ota_size, erase_size: sector_size, program_size: 1, use: FlashUse.update };
}

uint header_u32(size_t offset)
{
    const(ubyte)* b = transfer.header.ptr + offset;
    return cast(uint)b[0] | cast(uint)b[1] << 8 | cast(uint)b[2] << 16 | cast(uint)b[3] << 24;
}

bool valid_header()
{
    // This checks the RBL container. The bootloader decrypts and inflates its payload, and writes all that comes out,
    // whatever size the header gives.
    const(ubyte)* h = transfer.header.ptr;
    // Every loader calls its target "app". The packer names the other chips' images in the RBL serial field.
    const(char)[] tag = cast(const(char)[])h[52 .. 60];
    version (BK7231N)
        immutable ours = tag != "xh-wb3s\0" && tag != "bk7239n\0";
    else
        immutable ours = tag == board_tag;
    if (!ours)
        return false;
    return header_u32(0) == 0x004C4252 && h[4] == 2 && h[5] == 1 &&
           header_u32(12) == 0x00707061 && header_u32(84) != 0 && header_u32(84) <= application_capacity &&
           header_u32(88) == transfer.total - header_size && !(header_u32(88) & 15) &&
           calculate_crc!(Algorithm.crc32_iso_hdlc)(transfer.header[0 .. 92]) == header_u32(92);
}

unittest
{
    version (BK7238)
        static assert(download_capacity == 632 * 1024);
    uint handle;
    assert(ota_begin(ota_partition_size() + 1, handle) < 0 && !handle);
    assert(ota_begin(header_size, handle) < 0 && !handle);

    // Exercise header validation without publishing or erasing any flash.
    scope (exit) transfer = Transfer.init;
    transfer.total = header_size + 16;
    transfer.header[0 .. 6] = cast(const(ubyte)[])"RBL\0\x02\x01";
    transfer.header[12 .. 15] = cast(const(ubyte)[])"app";
    transfer.header[52 .. 60] = cast(const(ubyte)[])board_tag;
    transfer.header[88] = 16;
    static void set_size(uint size)
    {
        foreach (i; 0 .. 4)
            transfer.header[84 + i] = cast(ubyte)(size >> (8 * i));
        immutable crc = calculate_crc!(Algorithm.crc32_iso_hdlc)(transfer.header[0 .. 92]);
        foreach (i; 0 .. 4)
            transfer.header[92 + i] = cast(ubyte)(crc >> (8 * i));
    }
    set_size(application_capacity);
    assert(valid_header());
    transfer.header[92] ^= 1;
    assert(!valid_header());
    set_size(application_capacity + 1);
    assert(!valid_header());
    static immutable char[8][3] tags = ["\0\0\0\0\0\0\0\0", "xh-wb3s\0", "bk7239n\0"];
    foreach (ref tag; tags)
    {
        transfer.header[52 .. 60] = cast(const(ubyte)[])tag[];
        set_size(application_capacity);
        assert(valid_header() == (tag == board_tag));
    }
}
