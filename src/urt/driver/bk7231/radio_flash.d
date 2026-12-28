module urt.driver.bk7231.radio_flash;

version (BekenNative):

import urt.driver.bk7231.native_flash : factory, read;

nothrow @nogc:

version (BekenRadio)
{
    // The archive ignores failed reads and uses field lengths as copy sizes.
    // Validate one snapshot before exposing any of it to the SDK.
    private __gshared ubyte[1024] snapshot;
    private __gshared size_t used;
    private extern(C) int urt_rf_register(uint address, uint length);

    bool register_calibration()
    {
        used = 0;
        if (!read(factory, snapshot[]) || !valid_table(snapshot[]))
            return false;
        used = word(snapshot[4 .. 8]) + 8;
        return urt_rf_register(factory, used) != 0;
    }

    bool factory_mac(ref ubyte[6] mac)
    {
        if (!used && !(read(factory, snapshot[]) && valid_table(snapshot[])))
            return false;
        mac = table_mac(snapshot[])[0 .. 6];
        return true;
    }

    extern(C) uint urt_rf_read(ubyte* output, uint length, uint address)
    {
        if (!output || address < factory || address - factory >= used ||
            length > used - (address - factory))
            return 1;
        immutable offset = address - factory;
        output[0 .. length] = snapshot[offset .. offset + length];
        return 0;
    }
}

private:

// Records are little-endian and can start on odd or halfword boundaries.
uint word(const(ubyte)[] p) pure
    => p[0] | p[1] << 8 | p[2] << 16 | p[3] << 24;

const(ubyte)[] field(const(ubyte)[] table, uint tag) pure
{
    while (table.length >= 8)
    {
        immutable length = word(table[4 .. 8]);
        if (length > table.length - 8)
            return null;
        if (word(table) == tag)
            return table[8 .. 8 + length];
        table = table[8 + length .. $];
    }
    return null;
}

const(ubyte)[] table_mac(const(ubyte)[] data) pure
    => field(field(field(data, 0x00564c54), 0x11111100), 0x11111102);

bool valid_table(const(ubyte)[] data) pure
{
    if (data.length < 8 || word(data) != 0x00564c54)
        return false;
    auto records = field(data, 0x00564c54);
    auto common = field(records, 0x11111100);
    auto power = field(records, 0x22222200);
    auto mac = table_mac(data);
    if (mac.length != 6 || (mac[0] & 1) || !(mac[0] | mac[1] | mac[2] | mac[3] | mac[4] | mac[5]))
        return false;
    return field(common, 0x11111103).length == 4 &&
           field(common, 0x11111105).length == 4 &&
           field(common, 0x11111107).length == 8 &&
           field(power, 0x22222201).length == 4 &&
           field(power, 0x22222202).length == 14 &&
           field(power, 0x22222203).length == 14 &&
           field(power, 0x22222205).length == 4 &&
           field(power, 0x22222207).length == 40;
}

unittest
{
    immutable ubyte[19] bytes = [1,0,0,0,1,0,0,0,42,2,0,0,0,2,0,0,0,9,8];
    assert(field(bytes[], 2) == bytes[17 .. 19]);
    assert(!field(bytes[0 .. 18], 2).length);
    assert(!field(bytes[], 3).length);
    assert(!valid_table(bytes[]));
    immutable ubyte[8] overflow = [84,76,86,0,255,255,255,255];
    assert(!valid_table(overflow[]));
}
