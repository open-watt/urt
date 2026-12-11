module urt.driver.ipq6010.datapath;

import urt.driver.dma;
import urt.driver.ethernet : EthReadyCallback, EthSpeed;
import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_set_priority;
import urt.driver.qualcomm.timer : GenericTimer;
import urt.driver.ipq6010.edma : Descriptor, prepare_rx, prepare_tx, completed_rx, metadata_size;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

void set_rx_ready(EthReadyCallback callback)
{
    rx_ready = callback;
}

// A port's MAC takes its receive and transmit clocks from the 125 MHz PSGMII lane, divided to 25 MHz at 100 Mb/s and 2.5 MHz at 10.
void set_port_clocks(uint port, EthSpeed speed)
{
    foreach (direction; 0 .. 2)
    {
        immutable source = port_clock + 0x10 * (port - 1) + 8 * direction;
        immutable divider = port_clock_divider + 0x10 * (port - 1) + 4 * direction;
        gcc_write(source + 4, (gcc_read(source + 4) & ~clock_select) | (speed == EthSpeed.s1000m ? lane_div_1 : lane_div_5));
        gcc_write(divider, (gcc_read(divider) & ~0xf) | (speed == EthSpeed.s10m ? 9 : 0));
        gcc_write(source, gcc_read(source) | clock_update);
    }
    barrier();
}

bool start_dma(const ref GenericTimer timer)
{
    if ((!dma && !allocate_rings()) || !timer.frequency || !enable_clocks(timer))
        return false;

    // RouterBOOT supplies PPE and bus settings. Preserve its routing but
    // discard prefetched fill buffers before publishing any of our DMA addresses.
    enum uint[11] registers = [0x0c, 0x18, 0x1c, 0x20, 0x3c, 0x44, 0x48, 0x4c, 0x50, 0x5a000, rx_interrupt_control];
    uint[registers.length] saved = void;
    foreach (i, offset; registers)
        saved[i] = read(offset);
    stop_rings();
    if (!reset_edma(timer))
        return false;
    foreach (i, offset; registers)
        write(offset, saved[i]);

    immutable tx_start = read(tx_ring + consumer) & 0xffff;
    immutable txc_start = read(txc_ring + producer) & 0xffff;
    immutable rx_start = read(rx_ring + producer) & 0xffff;
    immutable fill_start = read(fill_ring + consumer) & 0xffff;
    if (tx_start >= tx_entries || txc_start >= tx_entries || rx_start >= rx_entries || fill_start >= fill_entries)
        return false;

    rx_posted = false;
    tx_in_flight = false;
    write(tx_ring + ring_base, dma_address(dma.tx_desc.ptr));
    write(tx_ring + ring_size, tx_entries);
    write(tx_ring + producer, tx_start);
    write(txc_ring + ring_base, dma_address(dma.tx_done.ptr));
    write(txc_ring + ring_size, tx_entries);
    write(txc_ring + consumer, txc_start);
    write(txc_ring + 0x14, 0);
    write(rx_ring + ring_base, dma_address(dma.rx_desc.ptr));
    write(rx_ring + ring_size, rx_entries | (metadata_size << 16));
    write(rx_ring + consumer, rx_start);
    write(fill_ring + ring_base, dma_address(dma.rx_fill.ptr));
    write(fill_ring + ring_size, fill_entries);
    write(fill_ring + producer, fill_start);
    write(0x1c, (read(0x1c) & ~(7u << 15)) | (7u << 15));
    write(0x5a000, (read(0x5a000) & ~15u) | 15u);

    refill();
    write(port_control, port_pad | port_enable);
    write(fill_ring + 0x1c, 1);
    write(rx_ring + 0x18, 1);
    write(tx_ring + 0x10, 1);
    if ((read(port_control) & port_enable) && (read(fill_ring + 0x1c) & 1) && (read(rx_ring + 0x18) & 1) && (read(tx_ring + 0x10) & 1))
    {
        irq_handler_set(rx_irq, &rx_interrupt);
        irq_line_set_priority(rx_irq, 0xa0);
        irq_line_enable(rx_irq);
        write(rx_interrupt_mask, 1);
        return true;
    }
    stop_rings();
    return false;
}

size_t poll_rx(scope ubyte[] frame, out uint port, out bool consumed, out bool restart)
{
    immutable index = read(rx_ring + consumer) & rx_mask;
    if (index == (read(rx_ring + producer) & rx_mask))
    {
        write(rx_interrupt_mask, 1);
        return 0;
    }
    consumed = true;
    barrier();
    const desc = Descriptor(volatileLoad(&dma.rx_desc[index].address), volatileLoad(&dma.rx_desc[index].flags));
    size_t length;

    // Descriptor word 0 can be zero on this hardware. The single outstanding
    // fill and its consumer tell us which software buffer completed.
    immutable cursor = read(fill_ring + consumer) & fill_mask;
    if (rx_posted && cursor == ((rx_slot + 1) & fill_mask))
    {
        enum more = 1u << 30;
        if (desc.flags & more)
        {
            // A fragmented packet cannot finish after consuming our lone fill.
            // Reset the engine before handing the buffer back to hardware.
            restart = true;
            return 0;
        }

        auto buffer = buffers.rx[];
        dma_complete_rx(buffer.ptr, buffer.length);
        immutable expected = dma_address(buffer.ptr);
        auto preheader = cast(uint*)buffer.ptr;
        bool source_written;
        foreach (i; metadata_size + 6 .. metadata_size + 12)
            source_written |= volatileLoad(&buffer[i]) != 0;
        if (volatileLoad(preheader) == expected && source_written)
        {
            size_t received;
            if (completed_rx(desc, buffer, expected, port, received) && received <= frame.length)
            {
                length = received;
                frame[0 .. length] = buffer[metadata_size .. metadata_size + length];
            }
        }
        rx_posted = false;
    }
    barrier();
    write(rx_ring + consumer, (index + 1) & rx_mask);
    refill();
    return length;
}

bool tx_stalled(const ref GenericTimer timer)
{
    if (!tx_in_flight)
        return false;
    poll_tx();
    return tx_in_flight && timer.read() - tx_started >= timer.ticks_at(100_000_000);
}

// TODO: every frame shares one buffer, so a frame waits for the one before it; give each ring slot its own.
bool transmit(const ref GenericTimer timer, uint port, scope const(ubyte)[] frame)
{
    immutable limit = timer.ticks_at(1_000_000);
    while (tx_in_flight)
    {
        poll_tx();
        if (timer.read() - tx_started >= limit)
            break;
    }
    if (tx_in_flight)
        return false;

    immutable index = read(tx_ring + producer) & tx_mask;
    immutable next = (index + 1) & tx_mask;
    auto buffer = buffers.tx[];
    if (next == (read(tx_ring + consumer) & tx_mask) ||
        !prepare_tx(dma.tx_desc[index], buffer, dma_address(buffer.ptr), port, frame))
        return false;

    dma_prepare_tx(buffer.ptr, metadata_size + frame.length);
    tx_started = timer.read();
    tx_in_flight = true;
    barrier();
    write(tx_ring + producer, next);
    return true;
}

private:

// RouterBOOT uses ring zero for transmit and completion.
enum uint tx_ring = 0x1000, txc_ring = 0x79000;
enum uint tx_entries = 8, fill_entries = 8;
enum uint rx_ring = 0x48000, fill_ring = 0x30000;
enum uint rx_interrupt_mask = 0x49004 + 15 * 0x1000, rx_interrupt_control = 0x4900c + 15 * 0x1000;
enum uint rx_irq = 32 + 346;
enum uint rx_entries = 16, buffer_size = 2048;
enum uint tx_mask = tx_entries - 1, rx_mask = rx_entries - 1, fill_mask = fill_entries - 1;
enum uint ring_base = 0, producer = 4, consumer = 8, ring_size = 12;

struct DmaArena
{
    align(64) Descriptor[tx_entries] tx_desc, tx_done;
    align(64) Descriptor[rx_entries] rx_desc;
    align(64) Descriptor[fill_entries] rx_fill;
}

struct PacketBuffers
{
    align(dma_buffer_alignment) ubyte[buffer_size] rx, tx;
}
static assert(buffer_size % dma_buffer_alignment == 0);

bool allocate_rings()
{
    import urt.mem.alloc : alloc, alloc_zeroed, free, MemFlags;

    auto packets = alloc(PacketBuffers.sizeof, PacketBuffers.alignof);
    if (!packets.ptr)
        return false;
    auto rings = alloc_zeroed(DmaArena.sizeof, DmaArena.alignof, MemFlags.dma);
    if (!rings.ptr)
    {
        free(packets);
        return false;
    }
    buffers = cast(PacketBuffers*)packets.ptr;
    dma = cast(DmaArena*)rings.ptr;
    return true;
}

__gshared DmaArena* dma;
__gshared PacketBuffers* buffers;
__gshared uint rx_slot;
__gshared bool rx_posted, tx_in_flight;
__gshared ulong tx_started;
__gshared EthReadyCallback rx_ready;

extern(C) extern __gshared uint ipq6010_dma_bias;

uint dma_address(const(void)* address)
{
    immutable physical = cast(uint)cast(size_t)address;
    return physical < 0x4000_0000 ? physical + ipq6010_dma_bias : physical;
}

uint read(uint offset) => volatileLoad(cast(uint*)(0x3ab0_0000u + offset));

void write(uint offset, uint value)
{
    volatileStore(cast(uint*)(0x3ab0_0000u + offset), value);
}

void rx_interrupt(uint)
{
    write(rx_interrupt_mask, 0);
    if (rx_ready)
        rx_ready();
}

void barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

enum uint gcc_base = 0x0180_0000;
enum uint reset_control = 0x68014, edma_reset = 0x0030_0000;
enum uint branch_enable = 1, branch_off = 1u << 31;
enum uint port_control = 4, port_pad = 1, port_enable = 2;

// Port clocks from Linux gcc-ipq6018.c and ipq6018_speed_clock_set in the QSDK U-Boot.
enum uint port_clock = 0x68020, port_clock_divider = 0x68400;
enum uint clock_select = 0x71f, lane_div_1 = 0x101, lane_div_5 = 0x109, clock_update = 1;

// Gate dependencies from OpenWrt ipq6018-ess.dtsi and Linux gcc-ipq6018.c.
// RouterBOOT has already supplied the parent clocks for its Ethernet transfer.
enum uint[] clock_branches = [
    0x26070, 0x68188, 0x68168, // System/NSS interconnect
    0x68300, 0x68304, 0x68190, 0x68194, // PPE and its interconnect
    0x68198, 0x6819c, // EDMA and configuration
];

uint gcc_read(uint offset) => volatileLoad(cast(uint*)(gcc_base + offset));

void gcc_write(uint offset, uint value)
{
    volatileStore(cast(uint*)(gcc_base + offset), value);
}

bool enable_clocks(const ref GenericTimer timer)
{
    foreach (offset; clock_branches)
    {
        immutable status = gcc_read(offset);
        if (!(status & branch_enable))
            gcc_write(offset, status | branch_enable);
    }
    barrier();

    immutable start = timer.read();
    immutable limit = timer.ticks_at(1_000_000);
    foreach (i; 0 .. 0x20000)
    {
        uint status;
        foreach (offset; clock_branches)
            status |= gcc_read(offset);
        if (!(status & branch_off))
            return true;
        if (timer.read() - start >= limit)
            break;
    }
    return false;
}

void stop_rings()
{
    write(port_control, 0);
    write(0x60, 0);
    foreach (ring; 0u .. 24u)
    {
        write(0x91004 + ring * 0x1000, 0);
        write(0x1010 + ring * 0x1000, 0);
    }
    foreach (ring; 0u .. 8u)
    {
        write(0x31004 + ring * 0x1000, 0);
        write(0x2901c + ring * 0x1000, 0);
    }
    foreach (ring; 0u .. 16u)
    {
        write(0x49004 + ring * 0x1000, 0);
        write(0x39018 + ring * 0x1000, 0);
    }
    barrier();
}

bool delay(const ref GenericTimer timer)
{
    immutable start = timer.read();
    immutable ticks = timer.ticks_at(100_000);
    foreach (i; 0 .. 0x20000)
        if (timer.read() - start >= ticks)
            return true;
    return false;
}

bool reset_edma(const ref GenericTimer timer)
{
    immutable saved = gcc_read(reset_control) & ~edma_reset;
    gcc_write(reset_control, saved | edma_reset);
    barrier();
    immutable asserted = delay(timer);
    gcc_write(reset_control, saved);
    barrier();
    return delay(timer) && asserted && !(gcc_read(reset_control) & edma_reset);
}

void poll_tx()
{
    immutable completion = read(txc_ring + consumer) & tx_mask;
    if (completion == (read(txc_ring + producer) & tx_mask))
        return;

    barrier();
    immutable address = volatileLoad(&dma.tx_done[completion].address);
    write(txc_ring + consumer, (completion + 1) & tx_mask);
    if (address == dma_address(buffers.tx.ptr))
        tx_in_flight = false;
}

void refill()
{
    if (rx_posted)
        return;
    immutable index = read(fill_ring + producer) & fill_mask;
    immutable next = (index + 1) & fill_mask;
    if (next == (read(fill_ring + consumer) & fill_mask))
        return;
    auto buffer = buffers.rx[];
    foreach (i; metadata_size .. metadata_size + 14)
        volatileStore(&buffer[i], cast(ubyte)0);
    prepare_rx(dma.rx_fill[index], buffer, dma_address(buffer.ptr));
    dma_prepare_rx(buffer.ptr, buffer.length);
    rx_slot = index;
    rx_posted = true;
    barrier();
    write(fill_ring + producer, next);
}
