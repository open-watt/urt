module probe;

import urt.driver.reset : system_reset_to_bootloader;
import urt.driver.sdmmc;
import urt.driver.timer : mtime_read;
import urt.driver.bl_common.uart : uart0_early_init, uart0_hw_puts;
import urt.result : Result;
import urt.time;
import core.volatile : volatileLoad;

nothrow @nogc:

extern(C) void app_init_drivers() {}

align(32) __gshared ubyte[32 * 512] _multi;
align(32) __gshared ubyte[512] _sector;
align(32) __gshared ubyte[32 * 512] _saved;
align(32) __gshared ubyte[32 * 512] _pattern;
align(32) __gshared ubyte[64] _small;
__gshared SdmmcHost _host;
__gshared SdmmcOperation _op;
__gshared bool _high_capacity;
__gshared uint _rca;
__gshared uint _timeout = 500;

void put(const(char)[] s) { uart0_hw_puts(s); }

void hex(uint v, int digits = 8)
{
    foreach_reverse (i; 0 .. digits)
    {
        char[1] c = "0123456789ABCDEF"[(v >> (4 * i)) & 15];
        uart0_hw_puts(c[]);
    }
}

void dec(uint v)
{
    char[10] b;
    size_t n = b.length;
    do { b[--n] = cast(char)('0' + v % 10); v /= 10; } while (v);
    uart0_hw_puts(b[n .. $]);
}

void poll_key()
{
    if (volatileLoad(cast(uint*)0x2000A084) & 0x3F00)
    {
        immutable k = volatileLoad(cast(uint*)0x2000A08C) & 0xFF;
        if (k == 'b')
        {
            put("probe: to loader\n");
            wait(5);
            system_reset_to_bootloader();
        }
    }
}

void wait(uint ms)
{
    immutable end = mtime_read() + ms.msecs.ticks;
    while (mtime_read() < end) {}
}

bool run(ubyte index, uint argument, SdmmcResponse response, void[] into = null, bool quiet = false, ushort block = 512, const(void)[] from = null)
{
    SdmmcCommand c;
    c.index = index;
    c.argument = argument;
    c.response = response;
    c.read_data = into;
    c.write_data = from;
    if (into.length || from.length) c.block_size = block;
    c.timeout = _timeout.msecs;
    _op.reset();
    Result r = sdmmc_submit(_host, _op, c);
    if (!r)
    {
        put("CMD"); dec(index); put(" submit refused\n");
        return false;
    }
    immutable end = mtime_read() + 9000.msecs.ticks;
    while (!_op.is_done)
    {
        if (mtime_read() > end)
        {
            put("CMD"); dec(index); put(" NEVER COMPLETED status="); hex(volatileLoad(cast(uint*)0x20060030));
            put(" state="); hex(volatileLoad(cast(uint*)0x20060024)); put("\n");
            for (;;) poll_key();
        }
    }
    if (!quiet || _op.error != SdmmcError.none)
    {
        put("CMD"); dec(index); put(" err="); dec(_op.error); put(" resp=");
        foreach_reverse (i; 0 .. 4) { hex(_op.response[i]); put(" "); }
        put("\n");
    }
    return _op.error == SdmmcError.none;
}

bool app(ubyte index, uint argument, SdmmcResponse response, void[] into = null, bool quiet = false, ushort block = 512)
    => run(55, _rca, SdmmcResponse.r1, null, true) && run(index, argument, response, into, quiet, block);

uint address(uint lba) => _high_capacity ? lba : lba * 512;
uint le32(const(ubyte)[] p) => p[0] | p[1] << 8 | p[2] << 16 | p[3] << 24;
uint le16(const(ubyte)[] p) => p[0] | p[1] << 8;

void dump(const(ubyte)[] p)
{
    foreach (row; 0 .. p.length / 16)
    {
        hex(cast(uint)(row * 16), 3); put(": ");
        foreach (b; p[row * 16 .. row * 16 + 16]) { hex(b, 2); put(" "); }
        foreach (b; p[row * 16 .. row * 16 + 16]) { char[1] c = b >= 32 && b < 127 ? cast(char)b : '.'; put(c[]); }
        put("\n");
    }
}

bool sector(uint lba) => run(17, address(lba), SdmmcResponse.r1, _sector[], true);

void identify_volume(uint lba)
{
    if (!sector(lba)) return;
    put("volume sector "); dec(lba); put("\n"); dump(_sector[0 .. 96]);
    if (_sector[3 .. 11] == cast(const(ubyte)[])"EXFAT   ")
    {
        immutable root = lba + le32(_sector[88 .. 92]) + (le32(_sector[96 .. 100]) - 2 << _sector[109]);
        put("exFAT root "); dec(root); put("\n");
        if (sector(root)) dump(_sector[]);
    }
    else if (_sector[82 .. 87] == cast(const(ubyte)[])"FAT32")
    {
        immutable root = lba + le16(_sector[14 .. 16]) + _sector[16] * le32(_sector[36 .. 40]) + (le32(_sector[44 .. 48]) - 2) * _sector[13];
        put("FAT32 root "); dec(root); put("\n");
        if (sector(root)) dump(_sector[]);
    }
    else if (_sector[54 .. 57] == cast(const(ubyte)[])"FAT")
    {
        immutable root = lba + le16(_sector[14 .. 16]) + _sector[16] * le16(_sector[22 .. 24]);
        put("FAT root "); dec(root); put("\n");
        if (sector(root)) dump(_sector[]);
    }
}

uint sum(const(ubyte)[] p)
{
    uint h = 2166136261;
    foreach (b; p) h = (h ^ b) * 16777619;
    return h;
}

bool compare_reads(uint start, const(char)[] what)
{
    uint[32] single;
    foreach (i; 0 .. 32)
    {
        if (!sector(start + i)) return false;
        single[i] = sum(_sector[]);
    }
    _multi[] = 0xA5;
    immutable t0 = mtime_read();
    if (!run(18, address(start), SdmmcResponse.r1, _multi[], true)) return false;
    immutable us = cast(uint)((mtime_read() - t0) / 1.usecs.ticks);
    uint bad;
    foreach (i; 0 .. 32) bad += sum(_multi[i * 512 .. i * 512 + 512]) != single[i];
    put(what); put(" 32 blocks at "); dec(start); put(": mismatched="); dec(bad); put(" us="); dec(us); put("\n");
    return bad == 0;
}

bool probe_card()
{
    SdmmcHostConfig config;
    config.bus_width = SdmmcBusWidth.four;
    config.clk_gpio = 12; config.cmd_gpio = 13;
    config.data_gpio[0] = 11; config.data_gpio[1] = 10; config.data_gpio[2] = 15; config.data_gpio[3] = 14;
    put("PLL="); hex(volatileLoad(cast(uint*)0x20000810)); put(" outputs="); hex(volatileLoad(cast(uint*)0x20000830)); put("\n");
    if (!sdmmc_open(_host, 0, config)) { put("open FAILED\n"); return false; }
    put("open ok clock="); hex(volatileLoad(cast(uint*)0x2006002C)); put(" state="); hex(volatileLoad(cast(uint*)0x20060024)); put("\n");
    wait(10);
    _rca = 0;
    if (!run(0, 0, SdmmcResponse.none)) return false;
    wait(2);
    immutable v2 = run(8, 0x1AA, SdmmcResponse.r7);
    if (!v2) run(0, 0, SdmmcResponse.none);
    uint tries;
    for (;; ++tries)
    {
        if (!app(41, v2 ? 0x40FF8000 : 0x00FF8000, SdmmcResponse.r3, null, true)) return false;
        if (_op.response[0] >> 31) break;
        if (tries == 100) { put("ACMD41 stuck busy\n"); return false; }
        wait(10);
    }
    _high_capacity = (_op.response[0] >> 30) & 1;
    put("OCR="); hex(_op.response[0]); put(" tries="); dec(tries); put("\n");
    if (!run(2, 0, SdmmcResponse.r2) || !run(3, 0, SdmmcResponse.r6)) return false;
    _rca = _op.response[0] & 0xFFFF0000;
    if (!run(9, _rca, SdmmcResponse.r2)) return false;
    immutable uint[4] csd = _op.response;
    if (csd[3] >> 30 == 1)
    {
        immutable c_size = (csd[1] >> 16) | (csd[2] & 0x3F) << 16;
        put("capacity MiB="); dec((c_size + 1) / 2); put("\n");
    }
    if (!run(7, _rca, SdmmcResponse.r1b)) return false;
    if (!app(51, 0, SdmmcResponse.r1, _small[0 .. 8], false, 8)) return false;
    put("SCR="); foreach (b; _small[0 .. 8]) hex(b, 2); put("\n");
    if (!run(16, 512, SdmmcResponse.r1)) return false;
    if (!compare_reads(0, "1-bit 400k")) return false;
    if (!app(6, 2, SdmmcResponse.r1) || !sdmmc_set_bus_width(_host, SdmmcBusWidth.four)) return false;
    if (!compare_reads(0, "4-bit 400k")) return false;
    if (!sdmmc_set_clock(_host, 25_000_000)) return false;
    if (!compare_reads(0, "4-bit 24M") || !compare_reads(8192, "4-bit 24M") || !compare_reads(32768, "4-bit 24M")) return false;
    uint failures;
    immutable want = sum(_multi[]);
    foreach (i; 0 .. 200)
    {
        if (!run(18, address(32768), SdmmcResponse.r1, _multi[], true) || sum(_multi[]) != want) ++failures;
        poll_key();
    }
    put("200 repeat reads: failures="); dec(failures); put("\n");

    bool ok = failures == 0;
    // A deselected card does not answer.
    run(7, 0, SdmmcResponse.none, null, true);
    put("deselected: "); run(17, 0, SdmmcResponse.r1, _sector[], true);
    ok &= expect(SdmmcError.timeout, "read of a silent card");
    run(18, 0, SdmmcResponse.r1, _multi[], true);
    ok &= expect(SdmmcError.timeout, "multi-block read of a silent card");
    if (!run(7, _rca, SdmmcResponse.r1b, null, true)) return false;
    ok &= compare_reads(32768, "after timeouts");
    // Host on one line, card on four.
    sdmmc_set_bus_width(_host, SdmmcBusWidth.one);
    run(17, 0, SdmmcResponse.r1, _sector[], true);
    ok &= expect(SdmmcError.crc, "width mismatch, one block");
    run(18, 0, SdmmcResponse.r1, _multi[], true);
    ok &= expect(SdmmcError.crc, "width mismatch, many blocks");
    sdmmc_set_bus_width(_host, SdmmcBusWidth.four);
    ok &= ready();
    ok &= compare_reads(32768, "after data errors");
    // CMD13 answers but sends no data, so only the software deadline ends it.
    immutable t0 = mtime_read();
    run(13, _rca, SdmmcResponse.r1, _sector[], true);
    immutable ms = cast(uint)((mtime_read() - t0) / 1.msecs.ticks);
    ok &= expect(SdmmcError.timeout, "data that never comes");
    put("  took ms="); dec(ms); put("\n");
    ok &= ms >= 500 && ms < 520;
    _timeout = 8000;
    immutable t1 = mtime_read();
    run(13, _rca, SdmmcResponse.r1, _sector[], true);
    put("hardware limit with an 8 s timeout: err="); dec(_op.error); put(" ms="); dec(cast(uint)((mtime_read() - t1) / 1.msecs.ticks));
    put(" caps="); hex(volatileLoad(cast(uint*)0x20060040)); put("\n");
    _timeout = 500;
    ok &= compare_reads(32768, "after the deadline");
    ok &= write_test(500_000);
    return ok;
}

bool expect(SdmmcError want, const(char)[] what)
{
    immutable good = _op.error == want;
    put(good ? "ok: " : "WRONG ERROR: "); put(what); put(" err="); dec(_op.error); put("\n");
    return good;
}

bool ready()
{
    foreach (i; 0 .. 1000)
    {
        if (!run(13, _rca, SdmmcResponse.r1, null, true)) return false;
        if ((_op.response[0] & 0x1F00) == 0x900) return true;
        wait(1);
    }
    put("card never became ready, status="); hex(_op.response[0]); put("\n");
    return false;
}

bool put_blocks(uint lba, const(ubyte)[] data)
    => run(data.length > 512 ? 25 : 24, address(lba), SdmmcResponse.r1, null, true, 512, data) && ready();

align(32) immutable ubyte[512] _in_flash = () { ubyte[512] a; foreach (i, ref b; a) b = cast(ubyte)(i * 7 ^ i >> 8 ^ 0x5A); return a; }();

bool flash_test(uint lba)
{
    if (!run(18, address(lba), SdmmcResponse.r1, _saved[], true)) return false;
    _pattern[0 .. 512] = _in_flash[];
    immutable wrote = put_blocks(lba, _in_flash[]);
    immutable error = _op.error;
    _sector[] = 0;
    immutable good = sector(lba) && _sector[] == _pattern[0 .. 512];
    put("write from flash at "); hex(cast(uint)_in_flash.ptr); put(good ? ": matches" : ": DIFFERS"); put(" wrote="); dec(wrote); put(" err="); dec(error); put("\n");
    if (!good) { dump(_sector[0 .. 32]); dump(_pattern[0 .. 32]); }
    return put_blocks(lba, _saved[]) && run(18, address(lba), SdmmcResponse.r1, _multi[], true) && _multi[] == _saved[];
}

bool write_test(uint lba)
{
    put(flash_test(lba) ? "ok: flash test restored\n" : "BAD: flash test restore\n");
    if (!run(18, address(lba), SdmmcResponse.r1, _saved[], true)) return false;
    bool ok = true;
    foreach (round; 0 .. 20)
    {
        uint x = 0x9E3779B9 * (round + 1);
        foreach (ref b; _pattern) { x ^= x << 13; x ^= x >> 17; x ^= x << 5; b = cast(ubyte)x; }
        immutable t0 = mtime_read();
        ok &= put_blocks(lba, _pattern[]);
        immutable us = cast(uint)((mtime_read() - t0) / 1.usecs.ticks);
        _multi[] = 0;
        ok &= run(18, address(lba), SdmmcResponse.r1, _multi[], true) && _multi[] == _pattern[];
        if (round == 0) { put("32-block write us="); dec(us); put("\n"); }
    }
    put(ok ? "ok: 20 multi-block writes read back\n" : "BAD multi-block writes\n");
    bool single = true;
    foreach (i; 0 .. 32)
        single &= put_blocks(lba + i, _pattern[(31 - i) * 512 .. (32 - i) * 512]);
    foreach (i; 0 .. 32)
        single &= sector(lba + i) && _sector[] == _pattern[(31 - i) * 512 .. (32 - i) * 512];
    put(single ? "ok: 32 single-block writes read back\n" : "BAD single-block writes\n");
    immutable restored = put_blocks(lba, _saved[]) && run(18, address(lba), SdmmcResponse.r1, _multi[], true) && _multi[] == _saved[];
    put(restored ? "ok: original contents restored\n" : "BAD: RESTORE FAILED\n");
    return ok && single && restored;
}

int main()
{
    uart0_early_init(22, 23, 2_000_000);
    foreach (n; 0 .. uint.max)
    {
        put("=== SD probe run "); dec(n); put(" (send b for loader)\n");
        put(probe_card() ? "=== PASS\n" : "=== FAIL\n");
        if (_host.is_open) sdmmc_close(_host);
        foreach (i; 0 .. 500) { wait(20); poll_key(); }
    }
    return 0;
}
