module urt.driver.bk7258.trng;

import urt.driver.bk7258 : reg_read, reg_write;
import urt.driver.bk7258.timer : cycles, mtime_freq_hz;

nothrow @nogc:

// With its clock gated the generator gives the same first value every time, so the gate is bypassed while it runs.
// The vendor lets it run for 50 us and drops 16 words before using one. The register shifts in about a bit per cycle, so
// words read sooner than that share bits.
bool trng_read(ubyte[] dst)
{
    enum uint control = 0x458c_0008, enable = 0x458c_0010, data = 0x458c_0014;

    reg_write(control, 3);
    reg_write(enable, 1);
    wait(mtime_freq_hz / 20_000);
    foreach (_; 0 .. 16)
        reg_read(data);
    while (dst.length)
    {
        wait(128);
        immutable value = reg_read(data);
        immutable size_t n = dst.length < 4 ? dst.length : 4;
        foreach (i; 0 .. n)
            dst[i] = cast(ubyte)(value >> 8 * i);
        dst = dst[n .. $];
    }
    reg_write(enable, 0);
    reg_write(control, 1);
    return true;
}

private:

void wait(uint count)
{
    immutable start = cycles();
    while (cycles() - start < count)
    {}
}
