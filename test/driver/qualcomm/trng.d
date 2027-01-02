// The Qualcomm random source over a model of its generator, which can be slow, stuck or run dry.
module fixture;

import urt.driver.qualcomm.trng : trng_read;
import urt.time : get_time, MonoTime, msecs, Duration;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

uint mmio_read(size_t addr)
{
    switch (addr)
    {
    case clock_halt: return clock_stuck || !(votes & 1 << 8) ? 1u << 31 : 0;
    case clock_votes: return votes;
    case lfsr: return oscillators;
    case config: return enabled;
    case status:
        const start = get_time();
        while (get_time() - start < stall) {}
        return running && words_left && get_time() >= ready;
    case data:
        assert(running && words_left && get_time() >= ready, "read before the word was ready");
        --words_left;
        ready = get_time() + interval;
        if (words_left == repeat_at)
            return word;
        return word = words_left == zero_at ? 0 : word * 1664525 + 1013904223;
    default: assert(false, "unknown register");
    }
}

void mmio_write(size_t addr, uint value)
{
    switch (addr)
    {
    case clock_votes: votes = value; break;
    case lfsr:
        assert(may_set_up, "the secure firmware's setup must be left alone");
        oscillators = value;
        break;
    case config:
        assert(may_set_up, "the secure firmware's setup must be left alone");
        enabled = value;
        break;
    default: assert(false, "unknown register");
    }
}

int main()
{
    ubyte[32] a = 0, b = 0;

    clock_stuck = true;
    assert(!timed(a) && a == typeof(a).init, "a stuck clock must fail");
    clock_stuck = false;

    words_left = 0;
    assert(!timed(a) && a == typeof(a).init, "a silent generator must fail");

    // The boot loader may have left it running on fewer oscillators.
    words_left = plenty;
    oscillators = 0xffff_000d;
    enabled = 2;
    assert(timed(a));
    version (IPQ4018)
        assert(oscillators == 0xffff_dddd, "the first read must configure it");
    assert(timed(b) && a != b, "two reads must differ");

    a = 0;
    assert(timed(a[0 .. 7]) && a[6] && a[7 .. $] == b.init[7 .. $], "a short tail must stay in bounds");

    words_left = 4;
    a = 0;
    assert(!timed(a) && a[15] && a[16 .. $] == b.init[16 .. $], "running dry must fail after the words it had");

    words_left = plenty;
    zero_at = plenty - 3;
    assert(!timed(a), "a zero word must fail");
    zero_at = uint.max;

    words_left = plenty;
    repeat_at = plenty - 3;
    assert(!timed(a), "a repeated word must fail");
    repeat_at = uint.max;
    assert(timed(a), "one bad word must not stop later reads");

    // Each word comes in time, but all of them together take too long.
    words_left = plenty;
    interval = 4.msecs;
    a = 0;
    assert(!timed(a) && a[0 .. 4] != b.init[0 .. 4] && a[28 .. $] == b.init[28 .. $], "the time limit must cover the whole request");

    // The same with every word ready at once, as when something else holds up the caller.
    interval = Duration();
    stall = 4.msecs;
    a = 0;
    assert(!timed(a) && a[0 .. 4] != b.init[0 .. 4] && a[28 .. $] == b.init[28 .. $], "the time limit must hold while words are ready");
    stall = 11.msecs;
    a = 0;
    assert(!timed(a[0 .. 4]) && a == b.init, "a last word that comes too late must fail");
    stall = Duration();
    assert(timed(a), "a late word must not stop later reads");
    return 0;
}


private:

version (IPQ4018)
{
    enum bool may_set_up = true;
    enum size_t clock_votes = 0x0180_6000, prng = 0x0002_2000;
}
else
{
    enum bool may_set_up = false;
    enum size_t clock_votes = 0x0180_b004, prng = 0x000e_3000;
}
enum size_t clock_halt = 0x0181_3004;
enum size_t data = prng, status = prng + 0x004, lfsr = prng + 0x100, config = prng + 0x104;
enum uint plenty = 1000;

__gshared bool clock_stuck;
__gshared uint votes, oscillators, enabled, words_left, word = 1;
__gshared uint zero_at = uint.max, repeat_at = uint.max;
__gshared MonoTime ready;
__gshared Duration interval, stall;

bool running() => (enabled & 2) && (oscillators & 0xffff);

bool timed(ubyte[] dst)
{
    const start = get_time();
    const ok = trng_read(dst);
    assert(get_time() - start < 200.msecs, "a read must end in time");
    return ok;
}
