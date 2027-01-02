module probe;

import urt.driver.reset : system_reset_to_bootloader;
import urt.driver.sdmmc;
import urt.driver.timer : mtime_read;
import urt.driver.bl_common.uart : uart0_early_init, uart0_hw_puts;
import urt.result : Result;
import urt.time;
import urt.driver.irq : irq_handler_set, irq_line_enable;
import core.volatile : volatileStore;
import core.volatile : volatileLoad;

nothrow @nogc:

enum REV = import("rev.txt");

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

__gshared bool _cut;
void poll_key()
{
    if (volatileLoad(cast(uint*)0x2000A084) & 0x3F00)
    {
        immutable k = volatileLoad(cast(uint*)0x2000A08C) & 0xFF;
        if (k == 'd') _cut = true;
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

bool write_test(uint lba)
{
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


__gshared uint _edges;
uint pad(uint pin) => volatileLoad(cast(uint*)(0x200008C4 + pin * 4));
void pad(uint pin, uint v) { volatileStore(cast(uint*)(0x200008C4 + pin * 4), v); }
enum uint in_en = 3, up = 1 << 4, down = 1 << 5, clr = 1 << 20, pend = 1 << 21, mask = 1 << 22, val = 1 << 28;

void on_pad(uint)
{
    ++_edges;
    immutable c = pad(14);
    // masked until re-armed, as a level would refire
    pad(14, c | mask | clr);
    pad(14, (c | mask) & ~clr);
}

void levels(const(char)[] what)
{
    put(what); put(" DAT3="); dec((pad(14) & val) != 0); put(" DAT2="); dec((pad(15) & val) != 0); put(" DAT1="); dec((pad(10) & val) != 0);
    put(" host lines="); hex((volatileLoad(cast(uint*)0x20060024) >> 20) & 15, 1); put("\n");
}

void arm(uint mode)
{
    uint c = (pad(14) & ~(15u << 16 | clr)) | mode << 16 | mask;
    pad(14, c | clr); pad(14, c); 
    pad(14, c & ~mask);
}



import urt.driver.adc;
import urt.driver.bl808.watchdog : wdt_start, wdt_feed;
import urt.driver.reset : reset_cause;
__gshared Adc _adc;
enum uint out_en = 1 << 6, sd = 0 << 8, gp = 11 << 8;

uint volts(ubyte channel, uint pin, uint pull)
{
    AdcInput input;
    AdcInputConfig config;
    config.channel = channel;
    config.bit_width = 12;
    if (!adc_input_open(_adc, input, config)) return 99999;
    pad(pin, 10 << 8 | pull | mask);
    wait(5);
    uint mv, total, good;
    foreach (i; 0 .. 16) if (adc_read_mv(_adc, input, mv)) { total += mv; ++good; }
    adc_input_close(input);
    return good ? total / good : 88888;
}

uint rise(uint pin, uint pull, uint limit_us)
{
    pad(pin, gp | in_en | out_en | mask);
    wait(1);
    if (pad(pin) & val) put("(not discharged) ");
    immutable t0 = mtime_read(), limit = limit_us * 1.usecs.ticks;
    pad(pin, gp | in_en | pull | mask);
    while (!(pad(pin) & val)) if (mtime_read() - t0 >= limit) return 0;
    return cast(uint)((mtime_read() - t0) / 1.usecs.ticks) + 1;
}

void measure()
{
    put("DAT3 mV none/down/up: "); dec(volts(4, 14, 0)); put(" "); dec(volts(4, 14, down)); put(" "); dec(volts(4, 14, up));
    put("  DAT1: "); dec(volts(7, 10, 0)); put(" "); dec(volts(7, 10, down)); put(" "); dec(volts(7, 10, up)); put("\n");
    put("rise us (0 = none in 50 ms) DAT3 float/down: "); dec(rise(14, 0, 50_000)); put(" "); dec(rise(14, down, 50_000));
    put("  DAT1 float: "); dec(rise(10, 0, 50_000)); put("  DAT2 float: "); dec(rise(15, 0, 50_000)); put("\n");
    pad(10, sd | in_en | up | mask); pad(15, sd | in_en | up | mask);
}

// The candidate driver: a present card is watched for a low level against the pull-down, an empty socket for a high level while floating.
__gshared bool _present, _fired;
__gshared ulong _fired_at;
__gshared uint _false;

void on_card(uint)
{
    immutable c = pad(14) | mask;
    pad(14, c | clr);
    pad(14, c & ~clr);
    _fired = true;
    _fired_at = mtime_read();
}

bool sense()
{
    pad(14, gp | in_en | out_en | mask);
    immutable t0 = mtime_read();
    while (mtime_read() - t0 < 20.usecs.ticks) {}
    pad(14, gp | in_en | mask);
    immutable t1 = mtime_read();
    while (mtime_read() - t1 < 100.usecs.ticks) {}
    return (pad(14) & val) != 0;
}

void watch()
{
    _fired = false;
    // The line starts at the level it is expected to keep.
    immutable uint c = (_present ? sd | down | 2 << 16 : sd | 3 << 16) | in_en | mask;
    pad(14, gp | in_en | out_en | (_present ? 1 << 24 : 0) | mask);
    immutable t0 = mtime_read();
    while (mtime_read() - t0 < 20.usecs.ticks) {}
    pad(14, c | clr);
    pad(14, c);
    while (mtime_read() - t0 < 200.usecs.ticks) {}
    pad(14, c | clr);
    pad(14, c);
    pad(14, c & ~mask);
}

void stamp() { put("["); dec(cast(uint)(mtime_read() / 1.msecs.ticks)); put(" ms] "); }

bool use_card()
{
    sdmmc_set_bus_width(_host, SdmmcBusWidth.one);
    if (!sdmmc_set_clock(_host, 400_000)) return false;
    wait(10);
    _rca = 0;
    run(0, 0, SdmmcResponse.none, null, true);
    if (!run(8, 0x1AA, SdmmcResponse.r7, null, true)) return false;
    foreach (i; 0 .. 100)
    {
        if (!app(41, 0x40FF8000, SdmmcResponse.r3, null, true)) return false;
        if (_op.response[0] >> 31) break;
        if (i == 99) { put("  card stays busy\n"); return false; }
        wait(10);
    }
    _high_capacity = (_op.response[0] >> 30) & 1;
    if (!run(2, 0, SdmmcResponse.r2, null, true) || !run(3, 0, SdmmcResponse.r6, null, true)) return false;
    _rca = _op.response[0] & 0xFFFF0000;
    return run(7, _rca, SdmmcResponse.r1b, null, true) && run(16, 512, SdmmcResponse.r1, null, true) && app(6, 2, SdmmcResponse.r1, null, true) &&
        sdmmc_set_bus_width(_host, SdmmcBusWidth.four) && sdmmc_set_clock(_host, 25_000_000) && compare_reads(32768, "4-bit 24M");
}

void led(bool on) { pad(21, gp | out_en | (on ? 1 << 24 : 0) | mask); }

__gshared SdmmcCardDetect[16] _event;
__gshared ulong[16] _event_at;
__gshared uint _head;
void changed(SdmmcCardDetect state)
{
    _event[_head & 15] = state;
    _event_at[_head & 15] = mtime_read();
    ++_head;
}

uint quick_rise()
{
    import urt.driver.irq : irq_critical;
    auto guard = irq_critical();
    pad(14, gp | in_en | down | mask);
    auto t = mtime_read(); while (mtime_read() - t < 50.usecs.ticks) {}
    immutable t0 = mtime_read();
    pad(14, gp | in_en | mask);
    while (!(pad(14) & val) && mtime_read() - t0 < 500.usecs.ticks) {}
    immutable r = cast(uint)((mtime_read() - t0) / 1.usecs.ticks);
    pad(14, sd | in_en | up | mask);
    return r;
}


uint reg(uint o) => volatileLoad(cast(uint*)(0x20060000 + o));


__gshared uint _completions, _failures, _checks;
bool count(ref SdmmcOperation, SdmmcCallbackContext) nothrow @nogc { ++_completions; return false; }

void kernel(bool on)
{
    immutable v = volatileLoad(cast(uint*)0x20000430);
    volatileStore(cast(uint*)0x20000430, on ? v | 1 << 13 : v & ~(1 << 13));
}

void delay_us(uint us) { immutable t = mtime_read(); while (mtime_read() - t < us.usecs.ticks) {} }
uint since(ulong t0) => cast(uint)((mtime_read() - t0) / 1.usecs.ticks);

void check(bool ok, const(char)[] what)
{
    ++_checks;
    if (!ok) ++_failures;
    put(ok ? "ok: " : "*** FAIL: "); put(what);
    put(" [err="); dec(_op.error); put(" resp="); hex(_op.response[0]); put(" done="); dec(_completions); put("]\n");
}

bool send(ubyte index, void[] data, uint timeout_ms)
{
    SdmmcCommand c;
    c.index = index; c.argument = address(32768); c.response = SdmmcResponse.r1; c.read_data = data; c.block_size = 512; c.timeout = timeout_ms.msecs;
    _op.reset(); _op.callback = &count; _completions = 0;
    return !!sdmmc_submit(_host, _op, c);
}

bool settle(uint ms)
{
    immutable end = mtime_read() + ms.msecs.ticks;
    while (!_op.is_done && mtime_read() < end) {}
    immutable done = _op.is_done;
    delay_us(3000);
    return done && _completions == 1;
}

bool again()
{
    wdt_feed();
    _op.callback = null;
    foreach (i; 0 .. 20) { if (run(13, _rca, SdmmcResponse.r1, null, true) && (_op.response[0] & 0x1F00) == 0x900) break; wait(1); }
    return compare_reads(32768, "  next request");
}

// A card that lost its lines mid command may need another reset before it listens.
bool fresh()
{
    _op.callback = null;
    foreach (i; 0 .. 3)
    {
        wdt_feed(); wait(5);
        if (use_card()) { if (i) { put("  took resets="); dec(i + 1); put("\n"); } return true; }
    }
    return false;
}

// What a block device does after a failed request: stop the card, wait for it, go on. Identify it again only if that fails.
bool recovers()
{
    _op.callback = null;
    wait(1);
    foreach (i; 0 .. 20)
    {
        wdt_feed();
        if (run(13, _rca, SdmmcResponse.r1, null, true))
        {
            immutable state = _op.response[0] >> 9 & 15;
            if (state == 4) { put("  card stopped after tries="); dec(i); put("\n"); return compare_reads(32768, "  next request"); }
            if (state == 5 || state == 6) run(12, 0, SdmmcResponse.r1b, null, true);
        }
        wait(1);
    }
    put("  identifying the card again\n");
    return fresh();
}

bool stopping() => reg(0x0C) >> 24 == 12;

// At 400 kHz a 4-bit block takes 2.6 ms. DAT3 is sampled between the requests.
void single()
{
    immutable before = _head;
    _op.callback = null;
    check(sdmmc_set_clock(_host, 400_000) && sdmmc_set_bus_width(_host, SdmmcBusWidth.four), "4-bit at 400 kHz");
    uint good, late;
    foreach (i; 0 .. 50)
    {
        wdt_feed();
        send(17, _sector[], 2);
        good += settle(500) && _op.error == SdmmcError.none;
        _op.callback = null;
        wait(i % 10 == 0 ? 250 : 7);
    }
    put("  finished="); dec(good); put(" of 50\n");
    check(good == 50, "2 ms timeout passes inside a 2.6 ms block, which finishes");
    // CMD17 sends one block of the 32 asked for, so the rest never comes.
    foreach (i; 0 .. 50)
    {
        wdt_feed();
        send(17, _multi[], 5);
        late += settle(500) && _op.error == SdmmcError.timeout;
        _op.callback = null;
        wait(i % 10 == 0 ? 250 : 7);
    }
    put("  timed out="); dec(late); put(" of 50\n");
    check(late == 50, "4-bit request that stalls times out");
    check(_head == before && sdmmc_card_detect(_host) == SdmmcCardDetect.present, "no card event after it");
    check(recovers(), "next request after it");
}

version (Inject)
{
    import urt.driver.bl_common.sdmmc : inject;

    ref ubyte raw(size_t i) => *cast(ubyte*)((cast(size_t)_multi.ptr & ~(1u << 30)) + i);

    // Without time for a started block, the deadline passes inside it and CMD12 cuts it short.
    void cuts(ubyte index)
    {
        _op.callback = null;
        check(fresh() && sdmmc_set_clock(_host, 400_000), index == 17 ? "cut single blocks short" : "cut multi-block reads short");
        immutable want = run(17, address(32768), SdmmcResponse.r1, _sector[], true) ? sum(_sector[]) : 0;
        uint cut, good;
        foreach (i; 0 .. 50)
        {
            wdt_feed();
            inject = 4;
            send(index, index == 17 ? _sector[] : _multi[], 2);
            cut += settle(500) && _op.error == SdmmcError.timeout;
            inject = 0;
            _op.callback = null;
            wait(7);
            if (!run(17, address(32768), SdmmcResponse.r1, _sector[], true) || sum(_sector[]) != want) break;
            ++good;
        }
        put("  cut short="); dec(cut); put(" next read good="); dec(good); put("\n");
        check(cut == 50 && good == 50, "every next read works");
    }

    // The reset is made to report failure while the DMA is running. The buffer is then filled and watched through its
    // uncached address. 2 leaves the clocks on, to show that the watch catches a DMA that goes on.
    void stuck_reset(uint how, ref const SdmmcHostConfig config)
    {
        _op.callback = null;
        check(fresh() && sdmmc_set_clock(_host, 400_000), how == 1 ? "stuck reset" : "stuck reset, clocks left on");
        inject = how;
        send(18, _multi[], 30);
        immutable once = settle(200);
        check(once && _op.error == SdmmcError.timeout, "one completion");
        foreach (i; 0 .. _multi.length) raw(i) = 0x5A;
        wait(150);
        uint touched;
        foreach (i; 0 .. _multi.length) touched += raw(i) != 0x5A;
        put("  bytes written after completion="); dec(touched); put("\n");
        check(how == 1 ? touched == 0 : touched != 0, how == 1 ? "buffer left alone" : "the watch sees a running DMA");
        _op.callback = null; if (_op.is_done) _op.reset();
        check(!sdmmc_set_clock(_host, 400_000) && !sdmmc_set_bus_width(_host, SdmmcBusWidth.one) && !send(17, _sector[], 50), "clock, width and command refused");
        inject = 0;
        sdmmc_close(_host);
        check(!!sdmmc_open(_host, 0, config), "reopen");
        wait(300);
        check(fresh(), "reopened host works");
    }
}

void timing()
{
    // The clock stops for 80 of the 100 ms, so the response lands late and the block needs time of its own.
    _op.callback = null;
    check(sdmmc_set_clock(_host, 400_000) && app(6, 0, SdmmcResponse.r1, null, true) && sdmmc_set_bus_width(_host, SdmmcBusWidth.one), "slow bus");
    // 1 Hz ends up at 46.9 kHz, where a block takes 88 ms, and 47,999,999 Hz at 24 MHz.
    static immutable uint[5] clocks = [ 1, 100_000, 400_000, 25_000_000, 47_999_999 ];
    immutable want = run(17, address(32768), SdmmcResponse.r1, _sector[], true) ? sum(_sector[]) : 0;
    foreach (clock; clocks)
    {
        uint good;
        immutable set = !!sdmmc_set_clock(_host, clock);
        immutable t = mtime_read();
        foreach (i; 0 .. 20)
        {
            wdt_feed();
            send(17, _sector[], 3);
            good += settle(500) && _op.error == SdmmcError.none && sum(_sector[]) == want;
            _op.callback = null;
        }
        put("  asked for Hz="); dec(clock); put(" good="); dec(good); put(" us each="); dec(since(t) / 20 - 3000); put("\n");
        check(set && good == 20, "one line, 3 ms timeout");
    }
    sdmmc_set_clock(_host, 400_000);
    foreach (blocks; [ 1, 32 ])
    {
        send(blocks == 1 ? 17 : 18, _multi[0 .. blocks * 512], 100);
        delay_us(20); kernel(false); wait(95); kernel(true);
        immutable once = settle(3000);
        check(once && _op.error == SdmmcError.none, "late response, then its first block");
        send(blocks == 1 ? 17 : 18, _multi[0 .. blocks * 512], 100);
        delay_us(400); kernel(false); wait(80); kernel(true);
        immutable once2 = settle(3000);
        check(once2 && _op.error == SdmmcError.none, "late first block");
    }
    check(again(), "after the late ones");
    // CMD17 sends one block of the 32 asked for. The card is then done and leaves CMD12 unanswered.
    immutable t1 = mtime_read();
    send(17, _multi[], 100);
    immutable once3 = settle(1000);
    put("  timeout 100 ms, one block then silence, completed at us="); dec(since(t1) - 3000); put("\n");
    check(once3 && _op.error == SdmmcError.timeout, "stall, then no CMD12 response");
    check(recovers(), "next request after the stall");
    version (Inject)
    {
    // The deadline passes inside the first block, which takes 10 ms, and the response to CMD12 is held back.
    inject = 4;
    immutable t2 = mtime_read();
    send(18, _multi[], 5);
    while (!stopping() && since(t2) < 400_000) {}
    immutable asked = since(t2);
    kernel(false); wait(4); kernel(true);
    immutable once4 = settle(1000);
    put("  timeout 5 ms, CMD12 at us="); dec(asked); put(" held for 4 ms, completed at us="); dec(since(t2) - 3000); put("\n");
    inject = 0;
    check(once4 && _op.error == SdmmcError.timeout, "stall, then a late CMD12 response");
    check(recovers(), "next request after the late stop");
    }
    send(18, _multi[], 100);
    delay_us(60_000); kernel(false);
    immutable quiet = mtime_read();
    immutable once = settle(1000);
    put("  stalled for us="); dec(since(quiet) - 3000); put("\n");
    check(once && _op.error == SdmmcError.timeout, "stall mid transfer ends");
}

// Follows the stall above, whose reset could not finish without the clock.
void dead_host()
{
    put("  kernel clock reg="); hex(volatileLoad(cast(uint*)0x20000430)); put("\n");
    foreach (i; 0 .. 3)
    {
        immutable sent = send(17, _sector[], 50);
        check(!sent || (settle(500) && _op.error != SdmmcError.none), sent ? "command on the dead host fails once" : "dead host refuses a command");
    }
    _op.callback = null;
    if (_op.is_done) _op.reset();
    sdmmc_set_clock(_host, 400_000); { immutable sent = send(17, _sector[], 50); check(!sent || (settle(500) && _op.error != SdmmcError.none), "dead host stays dead after a clock change"); _op.callback = null; if (_op.is_done) _op.reset(); }
    sdmmc_close(_host);
}

void sensing()
{
    immutable before = _head;
    immutable t0 = mtime_read();
    uint reads, bad;
    while (mtime_read() - t0 < 5000.msecs.ticks)
    {
        wdt_feed();
        if (!run(18, address(32768), SdmmcResponse.r1, _multi[], true)) ++bad;
        ++reads;
        if (reads % 8 == 0) wait(3);
    }
    put("  reads while sensing="); dec(reads); put(" bad="); dec(bad); put("\n");
    check(bad == 0 && sdmmc_card_detect(_host) == SdmmcCardDetect.present && _head == before, "sensing stays present under load");
}

int main()
{
    uart0_early_init(22, 23, 2_000_000);
    foreach (n; 0 .. 3) { put("=== review test, uRT "); put(REV); put("; send b for loader\n"); foreach (i; 0 .. 100) { wait(10); poll_key(); } }
    wdt_start(8000);
    SdmmcHostConfig config;
    config.bus_width = SdmmcBusWidth.four;
    config.cd_gpio = 14;
    config.on_card_change = &changed;
    check(!!sdmmc_open(_host, 0, config), "open");
    check(sdmmc_card_detect(_host) == SdmmcCardDetect.unknown, "state unknown after open");
    wait(350);
    check(_head == 1 && _event[0] == SdmmcCardDetect.present, "present reported once");
    fresh();
    if (!fresh())
    {
        put("=== CARD LOCKED UP, WAITING FOR A PULL\n");
        pulls(true);
    }
    check(fresh(), "card usable");
    sensing();
    single();
    timing();
    dead_host();
    check(!!sdmmc_open(_host, 0, config), "reopen");
    wait(300);
    check(fresh(), "reopened host works");
    check(write_test(500_000), "writes");
    version (Inject)
    {
        cuts(18);
        stuck_reset(2, config);
        stuck_reset(1, config);
    }
    put("=== UP TO HERE checks="); dec(_checks); put(" failures="); dec(_failures); put("\n");
    put("=== REVIEW TEST DONE checks="); dec(_checks); put(" failures="); dec(_failures); put("\n");
    put("=== READY FOR CARD PULLS\n");
    pulls(false);
    return 0;
}

void pulls(bool until_usable)
{
    uint tail = _head, reads, bad, low = uint.max, high;
    bool usable = !until_usable;
    for (uint tick; ; ++tick)
    {
        wdt_feed(); poll_key();
        version (Inject) if (_cut) { _cut = false; cuts(17); usable = false; }
        led((tick / 25) & 1);
        while (tail != _head)
        {
            immutable e = _event[tail & 15];
            stamp(); put(e == SdmmcCardDetect.present ? "EVENT INSERTED" : "EVENT REMOVED");
            put(" reads="); dec(reads); put(" bad="); dec(bad); put(" rise min/max="); dec(low); put("/"); dec(high); put("\n");
            ++tail; usable = false; low = uint.max; high = reads = bad = 0;
            if (tail == _head && e == SdmmcCardDetect.present) { wait(250); usable = fresh(); put(usable ? "card usable\n" : "CARD NOT USABLE\n"); if (usable && until_usable) return; }
        }
        if (!usable) { immutable r = quick_rise(); if (r < low) low = r; if (r > high) high = r; wait(10); }
        else foreach (i; 0 .. 5) { if (!run(17, address(32768), SdmmcResponse.r1, _sector[], true)) { if (++bad > 3) { usable = false; break; } } ++reads; wait(2); }
        if (tick % 500 == 499) { stamp(); put("events="); dec(_head); put(" detect="); dec(sdmmc_card_detect(_host)); put(" reads="); dec(reads); put(" bad="); dec(bad); put(" rise min/max="); dec(low); put("/"); dec(high); put("\n"); }
    }
}
