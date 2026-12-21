module urt.driver.ameba.identity;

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

private:

ulong factory_id()
{
    align(4) ubyte[1024] map;
    if (!EFUSE_LogicalMap_Read(map.ptr))
        return 0;

    const mac = map[0x11a .. 0x120];
    static immutable ubyte[6] blank = 0;
    static immutable ubyte[6] erased = 0xff;
    static immutable ubyte[6] fallback = [0, 0xe0, 0x4c, 0x87, 0x21, 1];
    if (mac == blank[] || mac == erased[] || mac == fallback[])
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

extern(C) uint EFUSE_LogicalMap_Read(ubyte* map);
extern(C) void FLASH_RxCmd(ubyte cmd, uint length, ubyte* data);
