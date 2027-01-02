// Loads and starts the radio processor, per Linux's qcom_q6v5_wcss.c and smp2p.c with OpenWrt's IPQ6018 patches.
module urt.driver.ipq6010.wcss;

public import urt.driver.ipq6010.image : SplitImage;

import urt.driver.ipq6010.image : load_image;
import urt.driver.ipq6010.scm;
import urt.driver.ipq6010.smem;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum WcssState : ubyte { off, starting, running, crashed }

enum WcssError : ubyte { none, shared_memory, image, no_memory, init_image, start }

__gshared int wcss_secure_error;

WcssState wcss_state()
    => cast(WcssState)volatileLoad(&_state);

// Returns once the processor is released; wcss_state() turns to running when it reports ready.
WcssError wcss_start(ref const SplitImage m3, ref const SplitImage q6)
{
    import urt.driver.irq : irq_handler_set, irq_line_enable;
    import urt.driver.qualcomm.gcc;
    import urt.driver.qualcomm.qgic2 : irq_set_edge;
    import urt.mem.alloc : alloc, free, MemFlags;

    wcss_secure_error = 0;
    map_reserved();
    if (!open_shared())
        return WcssError.shared_memory;

    // The secure firmware needs the random generator's clock and the debug bus clock.
    gcc(branch_ena_vote, gcc(branch_ena_vote) | 1 << 8);
    gcc(qdss_at_clock, gcc(qdss_at_clock) | 1);

    // It must be uncached: the secure firmware locks it while it reads.
    auto metadata = cast(ubyte[])alloc(q6.header.length, 4096, MemFlags.dma);
    if (!metadata.ptr)
        return WcssError.no_memory;
    scope (exit) free(metadata);
    metadata[] = q6.header[];
    barrier();
    wcss_secure_error = pil_call(PilCall.init_image, processor, cast(size_t)metadata.ptr);
    if (wcss_secure_error)
        return WcssError.init_image;

    auto memory = (cast(ubyte*)radio_start)[0 .. radio_end - radio_start];
    if (!load_image(m3, memory, radio_start) || !load_image(q6, memory, radio_start))
        return WcssError.image;
    barrier();

    volatileStore(&_state, WcssState.starting);
    foreach (i, line; lines)
    {
        irq_handler_set(line, i ? &watchdog : &signalled);
        irq_set_edge(line);
        irq_line_enable(line);
    }
    wcss_secure_error = pil_call(PilCall.auth_and_reset, processor);
    if (!wcss_secure_error)
        return WcssError.none;
    wcss_stop();
    return WcssError.start;
}

void wcss_stop()
{
    import urt.driver.irq : irq_line_disable;

    foreach (line; lines)
        irq_line_disable(line);
    pil_call(PilCall.shutdown, processor);
    volatileStore(&_state, WcssState.off);
}

// The memory shared with the radio processor alone.
Partition radio_partition()
    => find_partition(shared_memory, host_apps, host_wcss);

ubyte[] allocate_shared(ushort item, uint size)
{
    auto partition = radio_partition();
    if (!partition || !lock_shared())
        return null;
    auto memory = partition.allocate(item, size);
    barrier();
    volatileStore(cast(uint*)shared_lock, 0);
    return memory;
}

void ring_bell(uint bell)
{
    barrier();
    volatileStore(cast(uint*)doorbells, 1 << bell);
}

// What the processor wrote about its last crash.
const(char)[] wcss_crash_reason()
{
    auto text = cast(const(char)[])find_partition(shared_memory, host_global, host_global).find(421);
    foreach (i, c; text)
    {
        if (!c)
            return text[0 .. i];
    }
    return text;
}


private:

enum uint processor = 6;
enum size_t shared_start = 0x4aa0_0000;
enum uint radio_start = 0x4ab0_0000, radio_end = 0x5000_0000;
enum size_t shared_lock = 0x0190_5000 + 3 * 0x1000;
enum size_t doorbells = 0x0b11_1008;
enum uint signal_bell = 9;
enum uint qdss_at_clock = 0x29024;
enum uint spi = 32;
static immutable uint[2] lines = [spi + 322, spi + 325];

// Each side writes its own item; the values are bits the other side watches.
enum ushort signals_out = 428, signals_in = 435;
enum uint signals_size = 20 + 16 * 20;
enum Signal : uint { fatal = 1, ready = 2, handover = 4, stop_ack = 8 }

extern(C) extern __gshared ulong _translation_tables;

__gshared ubyte _state;
__gshared bool _signal_ack;
__gshared ubyte[] _out, _in;

ubyte[] shared_memory()
    => (cast(ubyte*)shared_start)[0 .. 0x10_0000];

// The boot code leaves the firmware's memory unmapped. This part becomes uncached and never executed.
void map_reserved()
{
    auto entries = &_translation_tables + 512;
    for (size_t block = shared_start; block < radio_end; block += 2 << 20)
    {
        if (!volatileLoad(entries + (block >> 21)))
            volatileStore(entries + (block >> 21), block | 0x0060_0000_0000_0405);
    }
    asm nothrow @nogc { "dsb ishst; isb" ::: "memory"; }
}

bool open_shared()
{
    _out = allocate_shared(signals_out, signals_size);
    if (!_out.ptr)
        return false;
    _in = null;
    _signal_ack = false;

    _out[] = 0;
    store(_out, 0, 0x504d_5324);
    store(_out, 8, host_apps | host_wcss << 16);
    store(_out, 12, 16 | 1 << 16);
    static immutable char[16] name = "master-kernel";
    _out[20 .. 36] = cast(const(ubyte)[])name[];
    barrier();
    store(_out, 4, 1 | 1 << 8);
    ring_bell(signal_bell);
    return true;
}

bool lock_shared()
{
    foreach (i; 0 .. 1_000_000)
    {
        volatileStore(cast(uint*)shared_lock, host_apps + 1);
        if (volatileLoad(cast(uint*)shared_lock) == host_apps + 1)
            return true;
    }
    return false;
}

void signalled(uint)
{
    if (!_in.ptr)
    {
        _in = radio_partition().find(signals_in);
        if (_in.length < signals_size)
        {
            _in = null;
            return;
        }
    }
    if ((word(_in, 4) & 0xff) != 1)
        return;

    foreach (i; 0 .. word(_in, 12) >> 16)
    {
        static immutable char[13] name = "slave-kernel\0";
        const at = 20 + i * 20;
        if (at + 20 > signals_size)
            break;
        if (_in[at .. at + name.length] != cast(const(ubyte)[])name[])
            continue;
        const bits = word(_in, at + 16);
        if (bits & Signal.fatal)
            volatileStore(&_state, WcssState.crashed);
        else if (bits & Signal.ready && _state == WcssState.starting)
            volatileStore(&_state, WcssState.running);
    }

    // This chip's firmware wants every signal acknowledged, not only a restart.
    _signal_ack = !_signal_ack;
    store(_out, 16, _signal_ack ? 2 : 0);
    ring_bell(signal_bell);
}

void watchdog(uint)
{
    volatileStore(&_state, WcssState.crashed);
}

void barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}
