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
    power,          // power-on or brownout
    pin,            // the reset line alone
    software,
    watchdog,
    crash,
}

enum bool has_reset_record = has_persist;
enum bool tracks_allocation_failure = has_reset_record;
version (BK7231N) enum ubyte reset_record_scratch_max = 3;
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
            version (BK7231N)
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
    version (BK7231N)
        beken_retention_write(m, beken_retention_scratch(beken_retention_read()));
    else static if (has_reset_record)
        record().set(m);
}

// Reset the part. For fault paths with nowhere to return to; hanging there leaves a dead board
// that no watchdog is arming and no boot guard can count.
version (RP2350)        enum bool has_system_reset = true;
else version (STM32)    enum bool has_system_reset = true;
else version (Beken)    enum bool has_system_reset = true;
else version (MT7621)   enum bool has_system_reset = true;
else version (BL808)    enum bool has_system_reset = true;
else version (BL618)    enum bool has_system_reset = true;
else version (Espressif) enum bool has_system_reset = true;
else                    enum bool has_system_reset = false;

version (STM32) version = CortexM;

noreturn system_reset()
{
    import core.volatile : volatileLoad, volatileStore;

    version (RP2350)
    {
        // A core reset leaves the peripherals configured, so the watchdog resets the chip as the ROM's reboot()
        // does, without the parameters it leaves in SCRATCH2-3.
        import urt.driver.rp2350 : mmio_write, watchdog_base, watchdog_reset_all;
        watchdog_reset_all();
        mmio_write(watchdog_base, 1u << 31);
    }
    else version (CortexM)
    {
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
        volatileStore(cast(uint*)0xE000ED0C, 0x05FA_0004);    // AIRCR SYSRESETREQ
        asm @nogc nothrow { "dsb sy" ::: "memory"; }
    }
    else version (Beken)
    {
        import urt.driver.irq : irq_global_disable;

        irq_global_disable();
        enum uint icu_peri_clk_pwd = 0x0080_2008;
        enum uint wdt_clk_pwd = 1 << 8;
        volatileStore(cast(uint*)icu_peri_clk_pwd, volatileLoad(cast(uint*)icu_peri_clk_pwd) | wdt_clk_pwd);
        // Watchdog control, key-sequenced: 0x5A then 0xA5 in [23:16], period in [15:0].
        enum uint wdt_ctrl = 0x0080_2900;
        volatileStore(cast(uint*)wdt_ctrl, 0x005A_0010);
        volatileStore(cast(uint*)wdt_ctrl, 0x00A5_0010);
        volatileStore(cast(uint*)icu_peri_clk_pwd, volatileLoad(cast(uint*)icu_peri_clk_pwd) & ~wdt_clk_pwd);
    }

    else version (MT7621)
    {
        import urt.driver.mt7621 : mmio_write, sysctl_base, sysc_rstctrl;
        mmio_write(sysctl_base + sysc_rstctrl, 1);
    }
    else version (Espressif)
        esp_restart();
    else version (BL808)
    {
        import urt.driver.bl808.reset : por_reset;
        por_reset(false);
    }
    else version (BL618)
    {
        import urt.driver.bl618.reset : chip_reset;
        chip_reset(false);
    }

    for (;;)
    {}
}

version (ESP32)         enum bool has_download_mode = true;
else version (RP2350)   enum bool has_download_mode = true;
else version (STM32)    enum bool has_download_mode = true;
else version (BL808)    enum bool has_download_mode = true;
else version (BL618)    enum bool has_download_mode = true;
else version (BK7231N)  enum bool has_download_mode = true;
else version (RouterBoot) enum bool has_download_mode = true;
else                    enum bool has_download_mode = false;

bool system_reset_to_bootloader()
{
    version (ESP32)
    {
        import urt.driver.esp32.reset : select_download_mode;
        select_download_mode();
        reset_record_mark(ResetMark.deliberate);
        system_reset();
    }
    else version (RP2350)
    {
        import urt.driver.rp2350.bootrom : rom_reboot, RebootType;
        if (!rom_reboot(RebootType.bootsel))
            return false;
        reset_record_mark(ResetMark.deliberate);
        return true;
    }
    else version (STM32)
    {
        import urt.driver.stm32 : reboot_to_bootloader;
        reset_record_mark(ResetMark.deliberate);
        return reboot_to_bootloader();
    }
    else version (BL808)
    {
        import urt.driver.bl808.reset : por_reset;
        reset_record_mark(ResetMark.deliberate);
        por_reset(true);
    }
    else version (BL618)
    {
        import urt.driver.bl618.reset : chip_reset;
        reset_record_mark(ResetMark.deliberate);
        chip_reset(true);
    }
    else version (BK7231N)
    {
        // The UART flasher must already be listening for the bootloader handshake.
        reset_record_mark(ResetMark.deliberate);
        system_reset();
    }
    else version (RouterBoot)
    {
        import urt.driver.routerboot : netboot_once;
        if (!netboot_once())
            return false;
        reset_record_mark(ResetMark.deliberate);
        system_reset();
    }
    else
        return false;
}

// Where the hardware cannot name a watchdog reset, a reset the record never saw coming is most likely one.
version (STM32)       enum bool has_watchdog_cause = true;
else version (RP2350) enum bool has_watchdog_cause = true;
else version (MT7621) enum bool has_watchdog_cause = true;
else version (Espressif) enum bool has_watchdog_cause = true;
else version (BL618)     enum bool has_watchdog_cause = true;
else                  enum bool has_watchdog_cause = false;

// Read once: the hardware latches its cause across later resets until it is cleared.
ResetCause reset_cause()
{
    version (STM32)
    {
        import urt.driver.stm32 : rcc_reset_cause;
        return rcc_reset_cause();
    }
    else version (MT7621)
    {
        import urt.driver.mt7621.watchdog : reset_by_watchdog;
        return reset_by_watchdog() ? ResetCause.watchdog : ResetCause.unknown;
    }
    else version (RP2350)
    {
        import urt.driver.rp2350.watchdog : watchdog_reset_cause;
        return watchdog_reset_cause();
    }
    else version (Espressif)
    {
        import urt.driver.esp32.reset : chip_reset_cause;
        return chip_reset_cause();
    }
    else version (Beken)
    {
        import urt.driver.bk7231.reset : chip_reset_cause;
        return chip_reset_cause();
    }
    else version (BL618)
    {
        import urt.driver.bl618.reset : chip_reset_cause;
        return chip_reset_cause();
    }
    else // BL808: HBN and PDS RESET_EVENT read alike for every reset, and the watchdog's WTS dies with its own reset
        return ResetCause.unknown;
}

// Two values up to reset_record_scratch_max. Zeroed when the retained record is lost or invalidated.
ubyte[2] reset_record_scratch()
{
    version (BK7231N)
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
    version (BK7231N)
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
    }
}


private:

static if (tracks_allocation_failure)
{
    __gshared ubyte allocation_failed;
    __gshared bool crash_recorded;
}

version (Espressif)
    extern (C) void esp_restart();

version (BK7231N)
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
            store_magic();
        }

        void set(ResetMark m, ubyte[2] scratch)
        {
            RecordWord w;
            w.mark = m;
            w.check = cast(ubyte)~m;
            w.scratch = scratch;
            w.store(&this);
            store_magic();
        }

        private void store_magic()
        {
            import core.volatile : volatileStore;
            volatileStore(&magic, magic_value);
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
