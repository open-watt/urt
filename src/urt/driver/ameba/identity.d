module urt.driver.ameba.identity;

version (AmebaD)
    import urt.driver.ameba.km0 : km0_park, km0_release;
import urt.driver.irq : irq_critical;
import urt.hash : fnv1a64;

nothrow @nogc:

ulong chip_unique_id()
{
    if (auto id = factory_id())
        return id;
    return flash_id();
}

/// Where the eFuse logical map keeps the Wi-Fi address.
enum size_t efuse_mac_offset = 0x11a;

/// Whether an eFuse Wi-Fi address was programmed: not blank, erased or the SDK's placeholder.
bool efuse_mac_programmed(scope const(ubyte)[] mac)
{
    static immutable ubyte[6] blank = 0;
    static immutable ubyte[6] erased = 0xff;
    static immutable ubyte[6] fallback = [0, 0xe0, 0x4c, 0x87, 0x21, 1];
    return mac != blank[] && mac != erased[] && mac != fallback[];
}

package uint read_wlan_map(ubyte* map)
{
    // Hal_EfuseParseIDCode ignores the MAC unless the map starts with 0x8721.
    if (!rom_EFUSE_LogicalMap_Read(map) || map[0] != 0x21 || map[1] != 0x87)
        return 0;

    // Without a channel plan the driver leaves out 5 GHz. This one adds all of it, to be used only where a network is heard.
    enum channel_plan = 0xc8, world = 0x0e;
    if (map[channel_plan] == 0xff)
        map[channel_plan] = world;

    auto mac = map[efuse_mac_offset .. efuse_mac_offset + 6];
    if (!(mac[0] & 1) && efuse_mac_programmed(mac))
        return 1;

    immutable id = flash_id();
    if (!id)
        return 0;
    immutable ubyte[6] generated = [0x02, 0x13, 0x37, cast(ubyte)(id >> 16), cast(ubyte)(id >> 8), cast(ubyte)id];
    mac[] = generated[];
    return 1;
}

private:

ulong factory_id()
{
    align(4) ubyte[1024] map;
    if (!rom_EFUSE_LogicalMap_Read(map.ptr))
        return 0;

    const mac = map[efuse_mac_offset .. efuse_mac_offset + 6];
    if (!efuse_mac_programmed(mac))
        return 0;
    immutable id = fnv1a64(mac);
    return id ? id : 1;
}

ulong flash_id()
{
    ubyte[12] data;
    {
        auto guard = irq_critical();
        if (!km0_park())
            return 0;
        scope(exit) km0_release();

        FLASH_RxCmd(0x9f, 3, data.ptr);
        if (data[0] != 0x68 || data[1] != 0x40 || data[2] != 0x16)
            return 0;
        FLASH_RxCmd(0x4b, data.length, data.ptr);
    }
    // The 64-bit factory ID, first byte most significant, as the flash reports it.
    const uid = data[4 .. $];
    foreach (b; uid[1 .. $])
        if (b != uid[0])
        {
            ulong id;
            foreach (x; uid)
                id = id << 8 | x;
            return id;
        }
    return 0;
}

version (AmebaD)
{
    extern(C) uint rom_EFUSE_LogicalMap_Read(ubyte* map);
    extern(C) void FLASH_RxCmd(ubyte cmd, uint length, ubyte* data);
}
else version (unittest)
{
    // Exercise the same ROM command sequence on hosted builds.
    __gshared ubyte[6] address;
    __gshared ubyte[3] jedec;
    __gshared ubyte[12] response;
    __gshared bool parked;
    __gshared uint commands;

    __gshared bool read_failed;
    __gshared bool bad_signature;
    __gshared uint reads;

    uint rom_EFUSE_LogicalMap_Read(ubyte* map)
    {
        ++reads;
        if (read_failed)
            return 0;
        map[0 .. 1024] = 0xff;
        map[0] = 0x21;
        map[1] = bad_signature ? 0 : 0x87;
        map[1023] = 0x5a;
        map[0x11a .. 0x120] = address[];
        return 1;
    }

    bool km0_park()
    {
        assert(!parked);
        parked = true;
        return true;
    }

    void km0_release()
    {
        assert(parked);
        parked = false;
    }

    void FLASH_RxCmd(ubyte cmd, uint length, ubyte* data)
    {
        assert(parked);
        if (commands == 0)
        {
            assert(cmd == 0x9f && length == jedec.length);
            data[0 .. length] = jedec[];
        }
        else
        {
            assert(commands == 1 && cmd == 0x4b && length == response.length);
            data[0 .. length] = response[];
        }
        ++commands;
    }

    package void set_test_identity(ubyte[6] mac, bool readable = true, bool signature = true,
                                   bool supported = true, bool uniform = false)
    {
        reads = commands = 0;
        address = mac;
        read_failed = !readable;
        bad_signature = !signature;
        jedec = [0x68, 0x40, 0x16];
        if (!supported)
            jedec[2] = 0x17;
        response = [1, 2, 3, 4, 0xfe, 0xdc, 0xba, 0x98, 0x76, 0x54, 0x32, 0x10];
        if (uniform)
            response[4 .. $] = 0x55;
    }

    package void check_test_identity(uint expected_commands)
    {
        assert(reads == 1 && commands == expected_commands && !parked);
    }

    unittest
    {
        set_test_identity([0x00, 0x11, 0x22, 0x33, 0x44, 0x55]);
        assert(chip_unique_id() == fnv1a64(address[]));
        assert(commands == 0 && !parked);

        address = [0, 0xe0, 0x4c, 0x87, 0x21, 1];
        assert(chip_unique_id() == 0xfedc_ba98_7654_3210UL);
        assert(commands == 2 && !parked);

        commands = 0;
        address[] = 0xff;
        jedec[2] = 0x17;
        assert(chip_unique_id() == 0);
        assert(commands == 1 && !parked);

        commands = 0;
        address[] = 0;
        jedec[2] = 0x16;
        response[4 .. $] = 0x55;
        assert(chip_unique_id() == 0);
        assert(commands == 2 && !parked);

        // A blank channel plan becomes the one that includes 5 GHz.
        ubyte[1024] map;
        set_test_identity([0x00, 0x11, 0x22, 0x33, 0x44, 0x55]);
        assert(read_wlan_map(map.ptr) && map[0xc8] == 0x0e);
    }
}
