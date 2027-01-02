// Chooses the rate to send each peer's frames at, for radios without firmware that does it.
module urt.driver.bl808_m0.rates;

nothrow @nogc:


/// Keeps a score of how often each rate arrives and uses the one that gets most across. Now and then a frame tries a faster one.
struct RateChoice
{
pure nothrow @nogc:

    enum size_t chain = 4;

    /// How many tries each rate of the chain is meant to get.
    enum uint tries_each = 2;

    /// Set in a rate that is the number of an 802.11n one (MCS) instead of a speed.
    enum ubyte ht = 0x80;

    // In units of 500 kb/s, as in a management frame, where the top bit marks the basic ones. The mask has a bit for each 802.11n rate of one stream.
    void start(scope const(ubyte)[] supported, uint ht_rates = 0)
    {
        this = RateChoice.init;
        const old = offers(supported, 22);
        foreach (rate; ladder)
            if (offers(supported, rate) && !(old && (rate == 12 || rate == 18)) && !(ht_rates && rate > (old ? 22 : 12)))
                _rates[_count++] = rate;
        if (!_count)
            _rates[_count++] = ladder[0];
        // The slowest one is no faster than 6 Mb/s and 11 Mb/s.
        foreach (ubyte i; 1 .. 8)
            if (ht_rates & 1 << i)
                _rates[_count++] = ht | i;
        while (_now + 1 < _count && _rates[_now + 1] <= 22)
            ++_now;
        foreach (ref score; _scores[0 .. _now + 1])
            score = first_score;
    }

    ubyte rate() const
        => _rates[_now];

    /// The rates to work down as tries fail, ending on the slowest. Comes once for each frame.
    ubyte[chain] retries()
    {
        uint from = _now;
        if (++_frames >= probe_every && _now + 1 < _count)
        {
            // Every other time it skips one, because a rate can be worse than the next faster one.
            _frames = 0;
            _skip = !_skip;
            from += _skip && _now + 2 < _count ? 2 : 1;
        }
        ubyte[chain] found;
        found[0] = _rates[from];
        foreach (i, ref rate; found[1 .. $])
        {
            const down = from == _now ? i + 1 : i;
            rate = _rates[i + 2 == chain || _now < down ? 0 : _now - down];
        }
        return found;
    }

    /// Takes the rates a frame was sent with. Tries counts every transmission of it.
    void sent(ref const ubyte[chain] used, bool arrived, uint tries)
    {
        foreach (step, rate; used)
        {
            const before = cast(uint)step * tries_each;
            if (tries <= before)
                break;
            const last = step + 1 == chain || tries <= before + tries_each;
            uint count = tries - before;
            if (count > tries_each)
                count = tries_each;
            foreach (i, known; _rates[0 .. _count])
            {
                if (known != rate)
                    continue;
                foreach (attempt; 0 .. count)
                    judge(_scores[i], last && arrived && attempt + 1 == count);
                break;
            }
        }
        uint best;
        foreach (i, rate; _rates[0 .. _count])
        {
            const worth = _scores[i] * 1000 / airtime(rate);
            if (worth >= best && worth)
            {
                best = worth;
                _now = cast(ubyte)i;
            }
        }
        if (!best)
            _now = 0;
    }

private:
    enum ubyte probe_every = 10;

    // A score of 255 means every try arrives.
    enum ubyte first_score = 192;

    // 6 and 9 Mb/s are only used without 11 Mb/s, which is faster and reaches as far.
    static immutable ubyte[12] ladder = [2, 4, 11, 12, 18, 22, 24, 36, 48, 72, 96, 108];
    static immutable ubyte[8] ht_speeds = [13, 26, 39, 52, 78, 104, 117, 130];

    static bool offers(scope const(ubyte)[] supported, ubyte rate)
    {
        foreach (offered; supported)
            if ((offered & 0x7f) == rate)
                return true;
        return false;
    }

    // Microseconds for a large packet with everything around it.
    static uint airtime(ubyte rate)
        => 150 + 24_000 / (rate & ht ? ht_speeds[rate & 7] : rate);

    static void judge(ref ubyte score, bool arrived)
    {
        if (!arrived)
            score -= (score + 7) / 8;
        else
            score = score ? cast(ubyte)(score + (255 - score + 7) / 8) : first_score;
    }

    ubyte[12] _rates, _scores;
    ubyte _count, _now, _frames;
    bool _skip;
}


unittest
{
    static immutable ubyte[12] every = [0x82, 0x84, 0x8b, 0x96, 0x0c, 0x12, 0x18, 0x24, 0x30, 0x48, 0x60, 0x6c];
    static immutable ubyte[8] newer = [0x8c, 0x12, 0x98, 0x24, 0xb0, 0x48, 0x60, 0x6c];

    // Sends frames over a channel where rates up to the limit arrive, apart from some percent of the tries. Returns how many started at the limit.
    static uint run(ref RateChoice choice, ubyte limit, uint frames, uint lost = 0)
    {
        uint best, random = 1;
        foreach (_; 0 .. frames)
        {
            const rates = choice.retries;
            best += rates[0] == limit;
            uint tries;
            bool arrived;
            for (; tries < 8 && !arrived; ++tries)
            {
                random = random * 1_103_515_245 + 12_345;
                arrived = rates[tries / 2] <= limit && (random >> 16) % 100 >= lost;
            }
            choice.sent(rates, arrived, tries);
        }
        return best;
    }

    RateChoice choice;
    choice.start(every);
    assert(choice.rate == 22 && choice.retries == [22, 11, 4, 2]);
    choice.start(newer);
    assert(choice.rate == 18 && choice.retries == [18, 12, 12, 12]);
    choice.start(null);
    assert(choice.rate == 2 && choice.retries == [2, 2, 2, 2]);
    run(choice, 2, 1000);
    assert(choice.rate == 2);

    foreach (limit; [2, 4, 11, 22, 24, 36, 48, 72, 96, 108])
    {
        choice.start(every);
        run(choice, cast(ubyte)limit, 300);
        assert(run(choice, cast(ubyte)limit, 1000) >= 890);
    }

    // 802.11n rates replace the faster old ones.
    choice.start(every, 0xff);
    run(choice, 0x87, 200);
    assert(choice.rate == 0x87 && choice.retries == [0x87, 0x86, 0x85, 2]);
    run(choice, 0x83, 200);
    assert(run(choice, 0x83, 1000) >= 890);
    choice.start(newer, 0xff);
    assert(choice.rate == 12);
    run(choice, 0x87, 200);
    assert(choice.retries == [0x87, 0x86, 0x85, 12]);

    // On a busy channel many tries fail at any rate, and slower ones would only take longer.
    choice.start(every, 0xff);
    run(choice, 0x87, 400, 30);
    assert(choice.rate >= 0x84);

    // It follows a channel that gets worse, and finds its way back.
    choice.start(every);
    run(choice, 108, 400);
    run(choice, 11, 40);
    assert(choice.rate <= 22);
    run(choice, 108, 600);
    assert(choice.rate == 108);

    // A peer that stops answering ends on the slowest rate.
    foreach (_; 0 .. 100)
    {
        const rates = choice.retries;
        choice.sent(rates, false, 8);
    }
    assert(choice.rate == 2);
}
