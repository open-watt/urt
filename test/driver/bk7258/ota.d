// The BK7258's update receiver over a modelled flash: the record appears only for a package that arrived intact.
module fixture;

import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : erases, has_record, programs, record, window;
import urt.driver.ota;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

uint mmio_read(size_t)
    => 0;

void mmio_write(size_t, uint)
{
}

int main()
{
    foreach (i, ref b; package_[header_size .. $])
        b = cast(ubyte)(i * 7 + (i >> 8));

    // Without the board's record window there is nowhere to ask for an install.
    make_header();
    assert(!ota_supported() && upload() < 0);

    has_record = true;
    reset_flash();
    assert(upload() == 0);
    assert(window[0 .. package_.length] == package_[]);
    assert(record[0 .. 4] == record_magic);

    // One wrong bit anywhere in the header is refused before the old record or package is touched.
    foreach (bit; 0 .. header_size * 8)
    {
        package_[bit / 8] ^= 1 << bit % 8;
        refused_untouched();
        package_[bit / 8] ^= 1 << bit % 8;
    }

    // So is a sound header that the bootloader can't install.
    make_header(0);
    refused_untouched();
    make_header(application_capacity + 1);
    refused_untouched();
    make_header();
    package_[0x34] = 'x';
    stamp_header();
    refused_untouched();

    // A package damaged after its header is stored, but nothing asks for its install.
    make_header();
    package_[$ - 1] ^= 1;
    reset_flash();
    assert(upload() < 0);
    foreach (b; record)
        assert(b == 0xFF);

    import core.stdc.stdio : printf;
    printf("BK7258 update receiver passed\n");
    return 0;
}

private:

enum header_size = 64;
enum payload_size = 2 * 4096 + 16;
enum application_capacity = 1728 * 1024;

static immutable ubyte[4] record_magic = [0xBA, 0xDC, 0xCD, 0xAB];
static immutable ubyte[4] old_record = [1, 2, 3, 4];

__gshared ubyte[header_size + payload_size] package_;

void reset_flash()
{
    window[] = 0xFF;
    record[] = 0xFF;
    record[0 .. 4] = old_record;
    programs = erases = 0;
}

void refused_untouched()
{
    reset_flash();
    assert(upload() < 0);
    assert(programs == 0 && erases == 0 && record[0 .. 4] == old_record);
}

void put(size_t offset, uint value)
{
    foreach (i; 0 .. 4)
        package_[offset + i] = cast(ubyte)(value >> (8 * i));
}

void make_header(uint unpacked_size = 0x10000)
{
    package_[0 .. header_size] = 0;
    put(0x00, 1);
    put(0x04, 0x4C5A4350);
    put(0x0C, 0x12345678);
    put(0x14, unpacked_size);
    put(0x18, header_size);
    put(0x20, payload_size);
    put(0x24, calculate_crc!(Algorithm.crc32_iso_hdlc)(package_[header_size .. $]));
    put(0x2C, 4096);
    package_[0x34 .. 0x3A] = cast(const(ubyte)[])"bk7258";
    stamp_header();
}

void stamp_header()
{
    put(0x08, 0);
    put(0x08, calculate_crc!(Algorithm.crc32_iso_hdlc)(package_[0 .. header_size]));
}

int upload()
{
    uint handle;
    if (ota_begin(package_.length, handle) < 0)
        return -1;
    for (size_t sent = 0; sent < package_.length; )
    {
        immutable n = package_.length - sent < 1000 ? package_.length - sent : 1000;
        if (ota_write(handle, package_[sent .. sent + n]) < 0)
        {
            ota_abort(handle);
            return -1;
        }
        sent += n;
    }
    return ota_end(handle);
}
