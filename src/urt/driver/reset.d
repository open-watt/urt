module urt.driver.reset;

import urt.attribute : has_persist, persist, used;

nothrow @nogc:


// A `running` mark left in place means the run ended without reaching a handler: a watchdog or hang.
enum ResetMark : ubyte
{
    none,           // no valid record: retained memory was lost, or the platform has none
    running,
    deliberate,
    crashed,
    updated,        // the record was left by another build: a firmware update
    suspected_oom,  // a fatal handler ran after an allocation failed
}

enum ResetCause : ubyte
{
    unknown,        // the hardware keeps no cause, or none it reports
    power,          // power-on
    pin,            // the reset line alone
    software,
    watchdog,
    crash,
    brownout,
    power_glitch,
    debugger,
    independent_watchdog,
    window_watchdog,
    low_power_fault,
    cpu_reset,
    gpio_wake,
    rtc_wake,
    invalid_instruction,
    instruction_fault,
    data_fault,
}

version (BK7231N) version = BekenRetention;
else version (BK7238) version = BekenRetention;

enum bool has_reset_record = has_persist;
enum bool tracks_allocation_failure = has_reset_record;
version (BekenRetention) enum ubyte reset_record_scratch_max = 3;
else              enum ubyte reset_record_scratch_max = ubyte.max;

void reset_note_allocation(bool failed)
{
    static if (tracks_allocation_failure)
    {
        import core.volatile : volatileStore;
        volatileStore(&allocation_failed, cast(ubyte)failed);
    }
}

void reset_record_crash()
{
    static if (tracks_allocation_failure)
    {
        import core.volatile : volatileLoad;
        if (crash_recorded)
            return;
        crash_recorded = true;
        reset_record_mark(volatileLoad(&allocation_failed) != 0 ? ResetMark.suspected_oom : ResetMark.crashed);
    }
    else
        reset_record_mark(ResetMark.crashed);
}

// Runs before anything reads @persist: another build's record reads `updated`, its floating @persist is zeroed.
void reset_record_begin()
{
    static if (has_reset_record)
    {
        import core.volatile : volatileLoad, volatileStore;
        import urt.build : build_id;
        import urt.hash : fnv1a;

        enum uint build = fnv1a(cast(const(ubyte)[])build_id);
        immutable uint layout = persist_layout();
        ResetRecord* r = record();
        immutable uint old_build = volatileLoad(&r.build);
        if (old_build == build && volatileLoad(&r.layout) == layout)
            return;

        zero_floating_persist(r);
        if (r.valid && old_build != build)
            r.set(ResetMark.updated, [0, 0]);
        volatileStore(&r.build, build);
        volatileStore(&r.layout, layout);
        writeback_persist();
    }
}

// The previous run's mark. The first call stamps this run as running; later ones repeat the
// answer, so boot order between callers does not matter.
ResetMark reset_record_take()
{
    static if (has_reset_record)
    {
        if (!_taken)
        {
            _taken = true;
            reset_record_begin();
            version (BekenRetention)
            {
                const word = beken_retention_read();
                const mark = cast(ResetMark)(word & 7);
                if ((word & beken_signature_mask) == beken_signature && mark >= ResetMark.running && mark <= ResetMark.max)
                    _mark = (word & beken_tag_mask) == beken_tag ? mark : ResetMark.updated;
                beken_retention_write(ResetMark.running, _mark == ResetMark.none || _mark == ResetMark.updated ? 0 : beken_retention_scratch(word));
            }
            else
            {
                ResetRecord* r = record();
                _mark = r.valid ? r.mark : ResetMark.none;
                if (_mark == ResetMark.none)
                    r.set(ResetMark.running, [0, 0]);
                else
                    r.set(ResetMark.running);
            }
        }
        return _mark;
    }
    else
        return ResetMark.none;
}

// Safe from a fault handler: only volatile memory or register access.
void reset_record_mark(ResetMark m)
{
    version (BekenRetention)
        beken_retention_write(m, beken_retention_scratch(beken_retention_read()));
    else static if (has_reset_record)
        record().set(m);
}

version (Embedded)
{
    version (RP2350)        import backend = urt.driver.rp2350.reset;
    else version (STM32)    import backend = urt.driver.stm32.reset;
    else version (Beken)    import backend = urt.driver.bk7231.reset;
    else version (MT7621)   import backend = urt.driver.mt7621.reset;
    else version (IPQ4018)  import backend = urt.driver.ipq4018.reset;
    else version (IPQ6010)  import backend = urt.driver.ipq6010.reset;
    else version (BL808)    import backend = urt.driver.bl808.reset;
    else version (BL618)    import backend = urt.driver.bl618.reset;
    else version (Espressif) import backend = urt.driver.esp32.reset;
    else version (BK7258)   import backend = urt.driver.bk7258.reset;
    else version (CH32)     import backend = urt.driver.ch32.reset;
    else version (AmebaD)   import backend = urt.driver.ameba.reset;
}

enum bool has_system_reset = __traits(compiles, backend.chip_reset());
enum bool has_download_mode = __traits(compiles, backend.bootloader_reset());

static if (has_system_reset)
{
    noreturn system_reset()
    {
        static if (has_reset_record)
            writeback_persist();
        backend.chip_reset();
    }
}
else
{
    noreturn system_reset()
    {
        for (;;)
        {}
    }
}

// Retained RAM behind a write-back cache keeps only what was cleaned to DRAM before the reset.
static if (__traits(compiles, backend.persist_writeback(null, 0)))
    alias persist_writeback = backend.persist_writeback;
else
    void persist_writeback(const(void)*, size_t) {}

static if (has_download_mode)
    alias system_reset_to_bootloader = backend.bootloader_reset;
else
    bool system_reset_to_bootloader()
        => false;

// A reset the record never saw coming can still be a watchdog on ports without a cause latch.
static if (__traits(compiles, backend.reports_watchdog_cause))
    enum bool has_watchdog_cause = backend.reports_watchdog_cause;
else
    enum bool has_watchdog_cause = false;

static if (__traits(compiles, backend.chip_reset_cause()))
    alias reset_cause = backend.chip_reset_cause;
else
    ResetCause reset_cause()
        => ResetCause.unknown;

// Two values up to reset_record_scratch_max. Zeroed when the retained record is lost or invalidated.
ubyte[2] reset_record_scratch()
{
    version (BekenRetention)
    {
        const scratch = beken_retention_scratch(beken_retention_read());
        return [cast(ubyte)(scratch & 3), cast(ubyte)(scratch >> 2)];
    }
    else static if (has_reset_record)
        return RecordWord(record()).scratch;
    else
        return [0, 0];
}

void reset_record_scratch(ubyte[2] value)
{
    version (BekenRetention)
    {
        assert(value[0] <= reset_record_scratch_max && value[1] <= reset_record_scratch_max);
        beken_retention_write(cast(ResetMark)(beken_retention_read() & 7), cast(uint)(value[0] | (value[1] << 2)));
    }
    else static if (has_reset_record)
    {
        ResetRecord* r = record();
        RecordWord w = RecordWord(r);
        w.scratch = value;
        w.store(r);
        persist_writeback(r, ResetRecord.sizeof);
    }
}


private:

static if (tracks_allocation_failure)
{
    __gshared ubyte allocation_failed;
    __gshared bool crash_recorded;
}

version (BekenRetention)
{
    import core.volatile : volatileLoad, volatileStore;
    import urt.build : build_id;
    import urt.hash : fnv1a;

    // The stock loader overwrites SRAM even on watchdog reset. SCTRL_SW_RETENTION's low
    // halfword survives that reset, and CEN clears it. The SDK reserves bit 16 for its WDT flag.
    // Keep bit 15 clear. The stock loader uses values such as 0xad12 for its own fault paths.
    // Low halfword: signature (2), build fingerprint (7), scratch (4), reset mark (3).
    static assert(ResetMark.max <= 7);
    enum uint beken_signature = 0x4000;
    enum uint beken_signature_mask = 0xc000;
    enum uint beken_tag_mask = 0x3f80;
    enum uint beken_tag = (fnv1a(cast(const(ubyte)[])build_id) << 7) & beken_tag_mask;

    uint* beken_retention_register()
        => cast(uint*)0x00800150;

    uint beken_retention_read()
        => volatileLoad(beken_retention_register());

    uint beken_retention_scratch(uint word)
        => (word & (beken_signature_mask | beken_tag_mask)) == (beken_signature | beken_tag) ? (word >> 3) & 15 : 0;

    void beken_retention_write(ResetMark mark, uint scratch)
    {
        auto reg = beken_retention_register();
        volatileStore(reg, (volatileLoad(reg) & 0xffff0000) | beken_signature | beken_tag | ((scratch & 15) << 3) | mark);
    }
}

static if (has_reset_record)
{
    __gshared bool _taken;
    __gshared ResetMark _mark;

    // Every field is a whole word, and every access a whole-word volatile load or store: the record
    // may live in ECC RAM that drops a partial write at reset, or in peripheral registers.
    struct ResetRecord
    {
    nothrow @nogc:
        enum uint magic_value = 0x5453_5257; // "WRST"

        uint magic;
        uint word;          // RecordWord: mark, check, scratch
        uint build;         // fnv1a of the build_id that last took the record
        uint layout;        // persist_layout() of that build

        bool valid() const
        {
            import core.volatile : volatileLoad;
            RecordWord w = RecordWord(&this);
            return volatileLoad(cast(uint*)&magic) == magic_value && w.check == cast(ubyte)~w.mark && w.mark <= ResetMark.max;
        }

        ResetMark mark() const => cast(ResetMark)RecordWord(&this).mark;

        void set(ResetMark m)
        {
            RecordWord w = RecordWord(&this);
            w.mark = m;
            w.check = cast(ubyte)~m;
            w.store(&this);
            commit();
        }

        void set(ResetMark m, ubyte[2] scratch)
        {
            RecordWord w;
            w.mark = m;
            w.check = cast(ubyte)~m;
            w.scratch = scratch;
            w.store(&this);
            commit();
        }

        private void commit()
        {
            import core.volatile : volatileStore;
            volatileStore(&magic, magic_value);
            persist_writeback(&this, ResetRecord.sizeof);
        }
    }

    union RecordWord
    {
    nothrow @nogc:
        struct
        {
            ubyte mark;
            ubyte check;
            ubyte[2] scratch;
        }
        uint word;

        this(const(ResetRecord)* r)
        {
            import core.volatile : volatileLoad;
            word = volatileLoad(cast(uint*)&r.word);
        }

        void store(ResetRecord* r) const
        {
            import core.volatile : volatileStore;
            volatileStore(&r.word, word);
        }
    }

    static assert(ResetRecord.sizeof == 16);

    version (Bouffalo)
    {
        // a fixed slot at the top of the core's half of HBN RAM, where every build finds it
        version (BL808_M0) enum size_t record_address = 0x2001_0800 - ResetRecord.sizeof;
        else               enum size_t record_address = 0x2001_1000 - ResetRecord.sizeof;
        ResetRecord* record() => cast(ResetRecord*)record_address;
    }
    else version (Espressif)
    {
        // IDF lays out RTC memory, so the record floats with the image and the stamps guard it.
        @persist @used __gshared ResetRecord _record;
        ResetRecord* record() => &_record;
    }
    else
    {
        // The linker script pins it where every build agrees.
        extern(C) extern __gshared ResetRecord __reset_record;
        ResetRecord* record() => &__reset_record;
    }

    version (ESP32_C2)
        extern(C) extern __gshared ubyte _noinit_start, _noinit_end;
    else version (Espressif)
        extern(C) extern __gshared ubyte _rtc_noinit_start, _rtc_noinit_end;
    else version (Bouffalo) {}
    else
        extern(C) extern __gshared ubyte _persist_start, _persist_end;

    ubyte[] floating_persist()
    {
        version (ESP32_C2)
            return (&_noinit_start)[0 .. &_noinit_end - &_noinit_start];
        else version (Espressif)
            return (&_rtc_noinit_start)[0 .. &_rtc_noinit_end - &_rtc_noinit_start];
        else version (Bouffalo)
            return null;    // the BL808 cores share HBN RAM, so neither may zero it; hbn.d validates its own
        else
            return (&_persist_start)[0 .. &_persist_end - &_persist_start];
    }

    uint persist_layout()
    {
        import urt.hash : fnv1a;
        ubyte[] p = floating_persist();
        size_t[2] bounds = [cast(size_t)p.ptr, p.length];
        return fnv1a(cast(const(ubyte)[])bounds[]);
    }

    void writeback_persist()
    {
        ubyte[] p = floating_persist();
        persist_writeback(p.ptr, p.length);
        persist_writeback(record(), ResetRecord.sizeof);
    }

    void zero_floating_persist(const(ResetRecord)* keep)
    {
        ubyte[] p = floating_persist();
        size_t at = cast(const(ubyte)*)keep - p.ptr;
        if (at < p.length)
        {
            p[0 .. at] = 0;
            p[at + ResetRecord.sizeof .. $] = 0;
        }
        else
            p[] = 0;
    }
}
