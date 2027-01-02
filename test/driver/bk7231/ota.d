// The RBL update receiver over a modelled flash: a package for another chip differs only in its tag.
module fixture;

import urt.crc : Algorithm, calculate_crc;
import urt.driver.flash : erases, programs, window;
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

    foreach (tag; tags)
    {
        make_header(tag);
        window[] = 0xFF;
        window[0 .. 4] = old_header;
        programs = erases = 0;
        if (tag == own_tag)
        {
            assert(upload() == 0);
            assert(window[0 .. package_.length] == package_[]);
            continue;
        }
        assert(upload() < 0);
        assert(programs == 0);
        // The BK7231N withdraws an old package as soon as an upload starts; the others leave it alone.
        version (BK7231N)
            assert(erases == 1);
        else
            assert(erases == 0 && window[0 .. 4] == old_header);
    }

    // A package damaged on the way is stored, but its header never is.
    make_header(own_tag);
    package_[$ - 1] ^= 1;
    window[] = 0xFF;
    assert(upload() < 0);
    foreach (b; window[0 .. header_size])
        assert(b == 0xFF);
    import core.stdc.stdio : printf;
    printf("RBL update receiver passed\n");
    return 0;
}

private:

enum header_size = 96;
enum payload_size = 2 * 4096 + 16;

version (BK7231N)
    enum own_tag = "\0\0\0\0\0\0\0\0";
else version (BK7238)
    enum own_tag = "xh-wb3s\0";
else
    enum own_tag = "bk7239n\0";

static immutable string[3] tags = ["\0\0\0\0\0\0\0\0", "xh-wb3s\0", "bk7239n\0"];
static immutable ubyte[4] old_header = [0x52, 0x42, 0x4C, 0x00];

__gshared ubyte[header_size + payload_size] package_;

void put(size_t offset, uint value)
{
    foreach (i; 0 .. 4)
        package_[offset + i] = cast(ubyte)(value >> (8 * i));
}

void make_header(const(char)[] tag)
{
    package_[0 .. header_size] = 0;
    package_[0 .. 6] = cast(const(ubyte)[])"RBL\0\x02\x01";
    package_[12 .. 15] = cast(const(ubyte)[])"app";
    package_[52 .. 60] = cast(const(ubyte)[])tag;
    put(76, calculate_crc!(Algorithm.crc32_iso_hdlc)(package_[header_size .. $]));
    put(84, 0x10000);
    put(88, payload_size);
    put(92, calculate_crc!(Algorithm.crc32_iso_hdlc)(package_[0 .. 92]));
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
