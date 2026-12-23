// Erase and program sequencing for NOR flash driven through sector erases and short program
// commands, confined to one writable window. A port supplies the device operations:
//
//   bool erase_sector(uint address)                   false if refused before changing anything
//   bool program(uint address, const(ubyte)[] data)   aligned units within one page; false as above
//   void invalidate(uint address, uint length)        drop cached copies of a changed range
//
// Each completed command is invalidated before the next, so a refusal part way through leaves
// no stale cached data for what was already changed.
module urt.driver.nor;

nothrow @nogc:


struct NorWindow
{
nothrow @nogc:
    uint start;
    uint end;

    // A window must be whole sectors inside the device.
    bool valid(uint device_size, uint sector) const
        => start < end && end <= device_size && start % sector == 0 && end % sector == 0;

    bool contains(uint address, size_t length) const
        => address >= start && address <= end && length <= end - address;
}

bool nor_erase(Device)(ref const NorWindow window, uint sector, uint address, size_t length)
{
    if (!window.contains(address, length) || address % sector || length % sector)
        return false;
    for (uint at = address; at - address < length; at += sector)
    {
        if (!Device.erase_sector(at))
            return false;
        Device.invalidate(at, sector);
    }
    return true;
}

// Splits `data` into commands of at most `max_command` bytes that stay within one `page` and
// cover whole `unit`s, padding with 0xFF so the neighbouring bytes are left as they are.
bool nor_program(Device, uint page, uint max_command, uint unit)(ref const NorWindow window, uint address, const(ubyte)[] data)
{
    static assert(max_command <= page && page % unit == 0);
    static assert(max_command % unit == 0 && (unit & (unit - 1)) == 0);
    if (!window.contains(address, data.length))
        return false;
    while (data.length)
    {
        immutable uint at = address & ~(unit - 1);
        immutable uint lead = address - at;
        immutable uint room = page - at % page;
        immutable uint span = room < max_command ? room : max_command;
        immutable size_t take = data.length < span - lead ? data.length : span - lead;
        immutable uint length = cast(uint)(lead + take + unit - 1) & ~(unit - 1);
        if (at < window.start || length > window.end - at)
            return false;
        ubyte[max_command] command = 0xFF;
        command[lead .. lead + take] = data[0 .. take];
        if (!Device.program(at, command[0 .. length]))
            return false;
        Device.invalidate(at, length);
        address += cast(uint)take;
        data = data[take .. $];
    }
    return true;
}


unittest
{
    // A 2 KiB device with 512-byte sectors, 256-byte pages and 12-byte program commands of
    // 4-byte units, behind a cache that only refreshes when invalidated.
    static struct Model
    {
    static nothrow @nogc:
        __gshared ubyte[2048] flash;
        __gshared ubyte[2048] cache;
        __gshared int allow;        // commands accepted before refusing; negative accepts all
        __gshared uint commands;
        __gshared uint[2][16] spans;

        void reset()
        {
            flash[] = 0xA5;
            cache[] = 0xA5;
            allow = -1;
            commands = 0;
        }

        bool accept(uint address, uint length)
        {
            if (allow == 0)
                return false;
            if (allow > 0)
                --allow;
            if (commands < spans.length)
                spans[commands] = [address, length];
            ++commands;
            return true;
        }

        bool erase_sector(uint address)
        {
            assert(address % 512 == 0);
            if (!accept(address, 512))
                return false;
            flash[address .. address + 512] = 0xFF;
            return true;
        }

        bool program(uint address, const(ubyte)[] data)
        {
            assert(address % 4 == 0 && data.length % 4 == 0 && data.length <= 12);
            assert(address / 256 == (address + data.length - 1) / 256);
            if (!accept(address, cast(uint)data.length))
                return false;
            flash[address .. address + data.length] &= data[];
            return true;
        }

        void invalidate(uint address, uint length)
        {
            cache[address .. address + length] = flash[address .. address + length];
        }
    }

    alias program = nor_program!(Model, 256, 12, 4);

    // Only whole sectors inside the device make a window.
    assert(NorWindow(1024, 2048).valid(2048, 512));
    assert(!NorWindow(1024, 2560).valid(2048, 512));
    assert(!NorWindow(1024, 1024).valid(2048, 512));
    assert(!NorWindow(1000, 2048).valid(2048, 512));
    assert(!NorWindow(2560, 3072).valid(2048, 512));

    immutable window = NorWindow(1024, 2048);
    immutable ubyte[8] data = [1, 2, 3, 4, 5, 6, 7, 8];

    // Ranges outside the window, misaligned erases and wrapping lengths change nothing.
    Model.reset();
    assert(!nor_erase!Model(window, 512, 512, 512));
    assert(!nor_erase!Model(window, 512, 2048, 512));
    assert(!nor_erase!Model(window, 512, 1536, 1024));
    assert(!nor_erase!Model(window, 512, 1024 + 64, 512));
    assert(!nor_erase!Model(window, 512, 1024, 100));
    assert(!nor_erase!Model(window, 512, 0xFFFF_FE00, 0x400));
    assert(!program(window, 1023, data[0 .. 2]));
    assert(!program(window, 2044, data[]));
    assert(!program(window, 0xFFFF_FFF0, data[]));
    assert(Model.commands == 0 && Model.flash[0] == 0xA5 && Model.flash[$ - 1] == 0xA5);

    // Both window edges are reachable.
    assert(nor_erase!Model(window, 512, 1024, 1024));
    assert(Model.commands == 2 && Model.flash[1023] == 0xA5 && Model.flash[1024] == 0xFF && Model.cache[2047] == 0xFF);
    assert(program(window, 1024, data[0 .. 1]) && program(window, 2047, data[7 .. 8]));
    assert(Model.flash[1024] == 1 && Model.flash[1025] == 0xFF && Model.flash[2046] == 0xFF && Model.flash[2047] == 8);

    // An unaligned write across a page edge splits there, and its padding leaves neighbours alone.
    Model.reset();
    Model.flash[1024 .. 2048] = 0xFF;
    Model.cache[] = Model.flash[];
    assert(program(window, 1024 + 253, data[0 .. 7]));
    assert(Model.commands == 2);
    assert(Model.spans[0] == [1024 + 252, 4] && Model.spans[1] == [1024 + 256, 4]);
    assert(Model.flash[1024 + 252] == 0xFF && Model.flash[1024 + 253 .. 1024 + 260] == data[0 .. 7]);
    assert(Model.flash[1024 + 260] == 0xFF && Model.cache == Model.flash);

    // A long write uses full commands within each page.
    ubyte[40] run;
    foreach (i, ref b; run)
        b = cast(ubyte)i;
    Model.commands = 0;
    assert(program(window, 1064, run[]));
    assert(Model.commands == 4 && Model.flash[1064 .. 1104] == run[] && Model.cache == Model.flash);

    // A refusal after earlier commands succeeded keeps what they changed visible through the cache.
    Model.reset();
    Model.flash[1024 .. 2048] = 0xFF;
    Model.cache[] = Model.flash[];
    Model.allow = 2;
    assert(!program(window, 1296, run[]));
    assert(Model.commands == 2 && Model.flash[1296 .. 1320] == run[0 .. 24] && Model.flash[1320] == 0xFF);
    assert(Model.cache == Model.flash);

    Model.reset();
    Model.allow = 1;
    assert(!nor_erase!Model(window, 512, 1024, 1024));
    assert(Model.flash[1024 .. 1536] == Model.cache[1024 .. 1536] && Model.flash[1024] == 0xFF && Model.flash[1536] == 0xA5);
}
