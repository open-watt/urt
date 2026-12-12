module urt.driver.bl_common.clock;

import core.volatile : volatileLoad;

nothrow @nogc:

uint peripheral_xclk_hz()
{
    version (BL618)
        return bl618_xclk_hz(volatileLoad(cast(uint*)0x2000_F030), volatileLoad(cast(uint*)0x2000_F10C));
    else
    {
        import urt.driver.bl808.clock : xclk_hz;
        return xclk_hz;
    }
}

version (BL618)
uint bl618_xclk_hz(uint hbn_glb, uint hbn_rsv3) pure
{
    if (!(hbn_glb & 1))
        return 32_000_000;
    // Match the SDK's 40 MHz fallback when ROM has not marked the crystal type valid.
    if ((hbn_rsv3 & 0xF0) != 0x80)
        return 40_000_000;
    static immutable uint[7] crystals = [0, 24_000_000, 32_000_000, 38_400_000, 40_000_000, 26_000_000, 32_000_000];
    immutable type = hbn_rsv3 & 0xF;
    return type < crystals.length ? crystals[type] : 0;
}
