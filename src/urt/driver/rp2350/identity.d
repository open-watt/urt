module urt.driver.rp2350.identity;

version (RP2350) import urt.driver.rp2350.bootrom : rom_chip_info;

nothrow @nogc:

version (RP2040)
ulong chip_unique_id()
{
    import urt.driver.rp2350.flash : flash_unique_id;
    static __gshared ulong id;
    if (!id)
        id = flash_unique_id();
    return id;
}
else
ulong chip_unique_id()
{
    uint[4] info;
    if (!rom_chip_info(info))
        return 0;
    ulong id = ulong(info[3]) << 32 | info[2];
    return id ? id : 1;
}
