/// Random numbers for AmebaD, which documents no hardware generator.
///
/// The noise source is the 131 kHz RC oscillator. The calibration counter reports how many
/// 40 MHz crystal cycles eight of its periods take, and that count jitters by a few cycles.
/// Samples pass the SP 800-90B health tests, are condensed with SHA-256 and seed the
/// SP 800-90A HMAC_DRBG that serves every request.
module urt.driver.ameba.trng;

import urt.digest.hmac : hmac_finalise, hmac_init, hmac_update, HMACContext;
import urt.digest.sha : sha_finalise, sha_init, sha_update, SHA256Context;

nothrow @nogc:

/// Fills `dst`. Fails, now and until reboot, once the noise source has failed a health test.
/// The first request blocks for about 200 ms unless `trng_seed` has completed.
bool trng_read(ubyte[] dst)
{
    while (!_ready)
        if (!trng_seed(seed_samples))
            return false;
    generate(dst);
    return true;
}

/// Collects up to `samples` towards the seed, about 120 us each. Call from a task that yields
/// until `trng_ready`. Returns false if the noise source has failed.
bool trng_seed(uint samples)
{
    if (_failed)
        return false;
    while (samples-- && !_ready)
    {
        ushort count;
        if (!sample(count) || !healthy(count))
        {
            _failed = true;
            _hash = SHA256Context.init;
            return false;
        }
        if (_collected == 0 || _collected == seed_samples / 2)
            sha_init(_hash);
        sha_update(_hash, (&count)[0 .. 1]);
        if (++_collected == seed_samples / 2)
            _seed[0 .. 32] = sha_finalise(_hash);
        else if (_collected == seed_samples)
        {
            _seed[32 .. 64] = sha_finalise(_hash);
            _key[] = 0;
            _value[] = 1;
            update(_seed);
            _seed[] = 0;
            _hash = SHA256Context.init;
            _ready = true;
        }
    }
    return true;
}

bool trng_ready() => _ready;

private:

// Measured on one RTL8720DN over 60 resets: at least 0.70 bits of min-entropy per sample, with
// and without conditioning on the previous sample. Credit 0.25, for 384 bits per seed.
enum uint seed_samples = 1536;

// SP 800-90B 4.4 cutoffs at 0.25 bits per sample and a false alarm rate of 2^-20.
enum uint repetition_cutoff = 81;
enum uint proportion_window = 512;
enum uint proportion_cutoff = 469;

__gshared bool _ready, _failed;
__gshared uint _collected;
__gshared SHA256Context _hash;
__gshared ubyte[64] _seed;
__gshared ubyte[32] _key, _value;

__gshared ushort _last, _reference;
__gshared uint _repeats, _window, _matches;

bool healthy(ushort count)
{
    _repeats = count == _last ? _repeats + 1 : 1;
    _last = count;
    if (_window == 0)
    {
        _reference = count;
        _matches = 0;
    }
    if (count == _reference)
        ++_matches;
    _window = (_window + 1) % proportion_window;
    return _repeats < repetition_cutoff && _matches < proportion_cutoff;
}

ubyte[32] mac(scope const(ubyte)[] tail, scope const(ubyte)[] data)
{
    HMACContext!SHA256Context h;
    hmac_init(h, _key[]);
    hmac_update(h, _value[]);
    hmac_update(h, tail);
    hmac_update(h, data);
    return hmac_finalise(h);
}

void update(scope const(ubyte)[] data)
{
    static immutable ubyte[2] rounds = [0, 1];
    foreach (i; 0 .. data.length ? 2 : 1)
    {
        _key = mac(rounds[i .. i + 1], data);
        _value = mac(null, null);
    }
}

void generate(ubyte[] dst)
{
    while (dst.length)
    {
        _value = mac(null, null);
        const n = dst.length < _value.length ? dst.length : _value.length;
        dst[0 .. n] = _value[0 .. n];
        dst = dst[n .. $];
    }
    update(null);
}

version (AmebaD)
{
    import core.volatile;
    import urt.driver.ameba.timer : mtime_freq_hz, mtime_read;

    enum uint osc_cal = 0x4800_2840;
    enum uint start = 1u << 31;
    enum uint select_131k = 3u << 24;

    // KM0 uses the counter only during its own startup.
    bool sample(out ushort count)
    {
        // The start bit crosses into the 131 kHz domain. Without an idle gap it sticks.
        volatileStore(cast(uint*)osc_cal, select_131k);
        wait(2);
        volatileStore(cast(uint*)osc_cal, select_131k | start);
        const begun = mtime_read();
        for (;;)
        {
            // An interrupt can take longer than the limit, so read the clock before the counter.
            const late = mtime_read() - begun > mtime_freq_hz / 500;
            const value = volatileLoad(cast(uint*)osc_cal);
            if (!(value & start))
            {
                count = cast(ushort)value;
                return true;
            }
            if (late)
                return false;
        }
    }

    void wait(uint ticks)
    {
        const begun = mtime_read();
        while (mtime_read() - begun < ticks) {}
    }
}
else version (unittest)
{
    public enum Noise { good, stuck, biased, dead }
    public __gshared Noise noise;
    __gshared uint seed = 1, taken;

    bool sample(out ushort count)
    {
        ++taken;
        seed = seed * 1664525 + 1013904223;
        const r = seed >> 24;
        final switch (noise)
        {
            case Noise.good:   count = cast(ushort)(2410 + (r & 3)); break;
            case Noise.stuck:  count = 2411; break;
            case Noise.biased: count = r < 8 ? 2410 : 2411; break;
            case Noise.dead:   return false;
        }
        return true;
    }

    public void reset_trng(Noise kind)
    {
        noise = kind;
        _ready = _failed = false;
        _collected = _repeats = _window = taken = 0;
        _last = 0;
    }

    unittest
    {
        // NIST CAVP HMAC_DRBG SHA-256, no reseed, no personalization, second 1024-bit output
        static immutable ubyte[48] entropy = [
            0xca, 0x85, 0x19, 0x11, 0x34, 0x93, 0x84, 0xbf, 0xfe, 0x89, 0xde, 0x1c, 0xbd, 0xc4, 0x6e, 0x68,
            0x31, 0xe4, 0x4d, 0x34, 0xa4, 0xfb, 0x93, 0x5e, 0xe2, 0x85, 0xdd, 0x14, 0xb7, 0x1a, 0x74, 0x88,
            0x65, 0x9b, 0xa9, 0x6c, 0x60, 0x1d, 0xc6, 0x9f, 0xc9, 0x02, 0x94, 0x08, 0x05, 0xec, 0x0c, 0xa8,
        ];
        static immutable ubyte[32] expected = [
            0xe5, 0x28, 0xe9, 0xab, 0xf2, 0xde, 0xce, 0x54, 0xd4, 0x7c, 0x7e, 0x75, 0xe5, 0xfe, 0x30, 0x21,
            0x49, 0xf8, 0x17, 0xea, 0x9f, 0xb4, 0xbe, 0xe6, 0xf4, 0x19, 0x96, 0x97, 0xd0, 0x4d, 0x5b, 0x89,
        ];
        _key[] = 0;
        _value[] = 1;
        update(entropy);
        ubyte[128] block;
        generate(block);
        generate(block);
        assert(block[0 .. 32] == expected);

        reset_trng(Noise.good);
        while (!trng_ready)
            assert(trng_seed(100));
        assert(taken == seed_samples);
        ubyte[40] a, b;
        assert(trng_read(a) && trng_read(b) && a != b && taken == seed_samples);

        foreach (kind; [Noise.stuck, Noise.biased, Noise.dead].noises)
        {
            reset_trng(kind);
            b[] = 0;
            assert(!trng_read(b) && !trng_ready && taken < seed_samples);
            noise = Noise.good;
            assert(!trng_seed(1) && !trng_read(b));
            foreach (x; b)
                assert(!x);
        }
        reset_trng(Noise.good);
    }
    Noise[3] noises(Noise[3] n) => n;
}
