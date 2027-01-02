// Updates for the BK7258's factory bootloader, which installs a compressed image that a record in flash points to.
module urt.driver.bk7258.ota;

version (BK7239N) {}
else:

import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : FlashPartition, FlashUse, find_flash_partition, flash_erase, flash_program;
import urt.driver.ota : ota_activation_unknown;
import urt.mem : memcpy;

nothrow @nogc:

bool ota_supported()
{
    FlashPartition slot, record;
    return find_partitions(slot, record);
}

size_t ota_partition_size()
{
    FlashPartition slot, record;
    return find_partitions(slot, record) ? slot.size : 0;
}

int ota_begin(size_t image_size, ref uint handle)
{
    handle = 0;
    if (_transfer.total || image_size <= Header.sizeof || image_size > ota_partition_size())
        return -1;
    _transfer = Transfer.init;
    _transfer.total = image_size;
    handle = 1;
    return 0;
}

int ota_write(uint handle, const(ubyte)[] data)
{
    FlashPartition slot, record;
    if (handle != 1 || !_transfer.total || data.length > _transfer.total - _transfer.received || !find_partitions(slot, record))
        return -1;
    while (data.length)
    {
        immutable offset = _transfer.received;
        if (offset < Header.sizeof)
        {
            immutable count = data.length < Header.sizeof - offset ? data.length : Header.sizeof - offset;
            memcpy(cast(ubyte*)&_transfer.header + offset, data.ptr, count);
            _transfer.received += count;
            data = data[count .. $];
            if (_transfer.received < Header.sizeof)
                break;
            // An old record must disappear before its image does.
            if (!valid_header(_transfer.header, _transfer.total) || !flash_erase(record, 0, record.size) ||
                !flash_erase(slot, 0, sector_size) || !flash_program(slot, 0, bytes(_transfer.header)))
            {
                _transfer.total = 0;
                return -1;
            }
            continue;
        }
        immutable room = sector_size - offset % sector_size;
        immutable count = data.length < room ? data.length : room;
        if (room == sector_size && !flash_erase(slot, offset, sector_size))
            return -1;
        if (!flash_program(slot, offset, data[0 .. count]))
            return -1;
        _transfer.crc = crc32(data[0 .. count], _transfer.crc);
        _transfer.received += count;
        data = data[count .. $];
    }
    return 0;
}

int ota_end(uint handle)
{
    if (handle != 1 || !_transfer.total)
        return -1;
    scope (exit) _transfer.total = 0;
    FlashPartition slot, record;
    if (_transfer.received != _transfer.total || _transfer.crc != _transfer.header.body_crc || !find_partitions(slot, record))
        return -1;
    // The bootloader installs nothing until this record is whole.
    immutable Record entry = make_record(slot.address, cast(uint)_transfer.total);
    if (flash_program(record, 0, (cast(const(ubyte)*)&entry)[0 .. Record.sizeof]))
        return 0;
    return flash_erase(record, 0, record.size) ? -1 : ota_activation_unknown;
}

void ota_abort(uint handle)
{
    if (handle == 1)
        _transfer.total = 0;
}


private:

enum sector_size = 4096;
enum application_start = 0x1_0000;      // as the core sees it, without the CRC behind every 32 bytes
enum application_capacity = 1728 * 1024;
enum uint full_image = 0x4c5a_4350;
enum ulong image_name = 0x38_3532_376b62;   // "bk7258"

struct Header
{
    uint magic;
    uint type;
    uint header_crc;        // of this header with a zero here; the bootloader ignores it for a full image
    uint new_crc;
    uint old_length;
    uint new_length;
    uint body_offset;
    uint body_start;
    uint body_length;
    uint body_crc;
    uint step;
    uint buffer_size;
    ubyte mode;
    ubyte file_index;
    ushort min_version;
    uint[2] name;           // the bootloader ignores these for a full image
    uint extension_length;
}
static assert(Header.sizeof == 64);

struct Record
{
    uint magic = 0xabcd_dcba;
    uint sum;
    uint image_size;
    uint write_count;
    uint control;
    uint offset;
    ubyte copy;
    ubyte state = 1;
    ubyte has_address = 1;
    ubyte ignore;
    uint application;
    uint room;
    uint backup;
    uint image;
    uint[5] unused;
}
static assert(Record.sizeof == 64);

struct Transfer
{
    Header header;
    size_t total, received;
    uint crc;
}

__gshared Transfer _transfer;

bool find_partitions(out FlashPartition slot, out FlashPartition record)
    => find_flash_partition(FlashUse.update, slot) && find_flash_partition("update-record", record);

const(ubyte)[] bytes(ref const Header h)
    => (cast(const(ubyte)*)&h)[0 .. Header.sizeof];

uint crc32(const(ubyte)[] data, uint crc)
    => calculate_crc!(Algorithm.crc32_iso_hdlc)(data, crc);

// The bootloader checks the unpacked image only after it has replaced the application, so the header that describes
// it must be sound.
bool valid_header(ref const Header h, size_t total)
{
    Header unstamped = h;
    unstamped.header_crc = 0;
    return crc32(bytes(unstamped), 0) == h.header_crc &&
           h.type == full_image && h.name[0] == cast(uint)image_name && h.name[1] == cast(uint)(image_name >> 32) &&
           h.new_length && h.new_length <= application_capacity && h.old_length <= application_capacity &&
           h.body_offset == Header.sizeof && !h.body_start && h.body_length == total - Header.sizeof &&
           !h.step && h.buffer_size == sector_size && !h.mode && !h.min_version && !h.extension_length;
}

Record make_record(uint image, uint size)
{
    Record r;
    r.image_size = size;
    r.application = application_start;
    r.room = 0x40_0000;     // the bootloader wants this to cover the application, the package and its buffers
    r.image = image;
    foreach (b; (cast(const(ubyte)*)&r)[8 .. Record.sizeof])
        r.sum += b;
    return r;
}
