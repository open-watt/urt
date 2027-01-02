module urt.driver.ipq4018.datapath;

import urt.driver.dma;
import urt.driver.ethernet : EthReadyCallback, eth_max_frame;
import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_set_priority;
import urt.driver.qualcomm.timer : GenericTimer;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

void set_egress_ports(uint ports)
{
    _tx_destination = (ports & 0x7f) << tx_port_shift;
}

void set_rx_ready(EthReadyCallback callback)
{
    _ready = callback;
}

alias ConfigureSwitch = bool function() nothrow @nogc;

void set_calibrated_switch(ConfigureSwitch configure)
{
    _configure_switch = configure;
}

bool switch_calibrated() => _configure_switch !is null;

bool start_dma(const ref GenericTimer)
{
    if (!_configure_switch)
        return false;
    if (start_calibrated())
        return true;
    // A base may already have been latched. Require a fresh ESS reset and
    // calibration before another open can enter this sequence.
    _configure_switch = null;
    return false;
}

private bool start_calibrated()
{
    foreach (queue; 0 .. 16)
        if (dma_read(tx_ring_base + queue * 4))
            return false;
    foreach (queue; 0 .. 8)
        if (dma_read(rx_ring_base + queue * 4))
            return false;
    if (!_buffers && !allocate_rings())
        return false;
    reset_dma_interrupts();
    // RouterBOOT 6.45.9 offsets 0x1294..0x1396; bit 16 latches both bases.
    dma_write(tx_control, 0x0100_0105);
    dma_write(0xa14, 0x1008);
    dma_write(rx_control, 2);
    dma_write(tx_ring_base, dma_address(_tx_ring));
    const indices = dma_read(tx_index);
    const head = indices >> 16;
    if (head >= tx_count)
        return false;
    dma_write(tx_index, (head << 16) | head);
    dma_write(tx_software_consumer, head);
    dma_write(tx_ring_size, tx_count);
    dma_write(rx_ring_base, dma_address(_rx_ring));
    if (dma_read(rx_ring_base) != dma_address(_rx_ring))
        return false;
    dma_write(rx_ring_size, (buffer_bytes << 16) | rx_count);
    dma_write(0x408, 0);
    barrier();
    dma_write(0x400, dma_read(0x400) | (1 << 16));
    if (!_configure_switch())
        return false;
    _rx_tail = rx_consumer();
    if (_rx_tail >= rx_count || (dma_read(misc_irq_status) & 0x1f00))
        return false;
    dma_write(rx_software_consumer, _rx_tail);
    dma_write(rx_index, (dma_read(rx_index) & ~0xfffu) | ((_rx_tail - 1) & (rx_count - 1)));
    dma_write(rss_type, 1);
    dma_write(rss_default, 0);
    dma_write(rss_priority, 0);
    foreach (i; 0 .. 16)
        dma_write(rss_table + i * 4, 0);
    irq_handler_set(rx_irq, &rx_interrupt);
    irq_line_set_priority(rx_irq, 0xa0);
    irq_line_enable(rx_irq);
    dma_write(rx_irq_mask, 1);
    dma_write(tx_control, 0x0100_0105 | tx_enable);
    dma_write(rx_control, 2 | rx_enable);
    return true;
}

size_t poll_rx(scope ubyte[] frame, out bool consumed, out bool)
{
    const consumer = rx_consumer();
    if (consumer >= rx_count || consumer == _rx_tail)
    {
        enable_rx_interrupt();
        return 0;
    }
    barrier();

    auto buffer = _buffers[tx_count + _rx_tail][];
    dma_complete_rx(buffer.ptr, buffer.length);
    const valid = rrd_valid(buffer);
    const count = valid ? rrd_count(buffer) : 1;
    const length = rrd_length(buffer);
    if (count > ((consumer - _rx_tail) & (rx_count - 1)))
    {
        enable_rx_interrupt();
        return 0;
    }

    consumed = true;
    size_t received;
    if (valid && count == 1 && length >= 14 && length <= eth_max_frame && length <= frame.length && rx_header_bytes + length <= buffer.length)
    {
        frame[0 .. length] = buffer[rx_header_bytes .. rx_header_bytes + length];
        received = length;
    }
    const released = count ? count : 1;
    rrd_clear(buffer);
    dma_prepare_rx(buffer.ptr, buffer.length);
    _rx_tail = (_rx_tail + released) & (rx_count - 1);
    dma_write(rx_software_consumer, _rx_tail);
    dma_write(rx_index, (_rx_tail - 1) & (rx_count - 1));
    return received;
}

bool tx_stalled(const ref GenericTimer) => false;

bool transmit(const ref GenericTimer, uint, scope const(ubyte)[] frame)
{
    const indices = dma_read(tx_index);
    const consumer = indices >> 16;
    const head = indices & 0xffff;
    const next = (head + 1) & (tx_count - 1);
    if (head >= tx_count || consumer >= tx_count || next == consumer)
        return false;

    auto buffer = _buffers[head][];
    buffer[0 .. frame.length] = frame[];
    const length = frame.length < 60 ? 60 : frame.length;
    buffer[frame.length .. length] = 0;
    dma_prepare_tx(buffer.ptr, length);
    _tx_ring[head] = TxDescriptor(cast(ushort)length, 0, tx_eop, dma_address(buffer.ptr), _tx_destination);
    barrier();
    dma_write(tx_software_consumer, consumer);
    dma_write(tx_index, (indices & 0xffff_0000) | next);
    return true;
}

private:

// IPQ4019 ESS EDMA, as described by the Linux ipqess driver.
enum uint dma_base = 0x0c08_0000;
enum uint rx_irq = 32 + 240;
enum uint rx_irq_status = 0x200, tx_irq_status = 0x208, misc_irq_status = 0x210;
enum uint rx_irq_mask = 0x300, tx_irq_mask = 0x340;
enum uint irq_control = 0x284, dma_irq_misc_mask = 0x214;
enum uint rx_software_consumer = 0x220, tx_software_consumer = 0x240;
enum uint tx_control = 0x404, tx_ring_size = 0x41c;
enum uint tx_ring_base = 0x420, tx_index = 0x460;
enum uint rss_priority = 0x820, rss_table = 0x840, rss_default = 0x890, rss_type = 0x894;
enum uint rx_ring_base = 0x950, rx_index = 0x9b0;
enum uint rx_ring_size = 0xa10, rx_control = 0xa18;
enum uint tx_enable = 1 << 5, rx_enable = 1 << 8;
enum uint tx_eop = 1u << 31, tx_port_shift = 18;
enum uint rx_header_bytes = 16, buffer_bytes = 2048;
enum uint tx_count = 16, rx_count = 32;
static assert(buffer_bytes % dma_buffer_alignment == 0);

struct TxDescriptor
{
    ushort length;
    ushort vlan;
    uint control;
    uint address;
    uint destination;
}

static assert(TxDescriptor.sizeof == 16);

__gshared TxDescriptor* _tx_ring;
__gshared uint* _rx_ring;
__gshared ubyte[buffer_bytes]* _buffers;
__gshared EthReadyCallback _ready;
__gshared ConfigureSwitch _configure_switch;
__gshared uint _rx_tail, _tx_destination;

uint dma_read(uint reg) => volatileLoad(cast(uint*)(dma_base + reg));

void dma_write(uint reg, uint value)
{
    volatileStore(cast(uint*)(dma_base + reg), value);
}

uint dma_address(const void* pointer) => cast(uint)pointer;

void barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

// Each RX buffer opens with the engine's 16-byte return descriptor.
ushort rrd(const(ubyte)[] buffer, uint word) => volatileLoad(cast(ushort*)buffer.ptr + word);
bool rrd_valid(const(ubyte)[] buffer) => (rrd(buffer, 7) & 0x8000) != 0;
uint rrd_count(const(ubyte)[] buffer) => rrd(buffer, 1) & 0xf;
uint rrd_length(const(ubyte)[] buffer) => rrd(buffer, 6) & 0x3fff;
void rrd_clear(ubyte[] buffer) => volatileStore(cast(ushort*)buffer.ptr + 7, cast(ushort)0);

uint rx_consumer() => (dma_read(rx_index) >> 16) & 0xfff;

// The status stays set while frames wait in the ring, so the line is masked until poll_rx has emptied it.
void rx_interrupt(uint)
{
    dma_write(rx_irq_mask, 0);
    if (_ready)
        _ready();
}

void enable_rx_interrupt()
{
    dma_write(rx_irq_status, 1u);
    dma_write(rx_irq_mask, 1);
}

void reset_dma_interrupts()
{
    foreach (q; 0 .. 8)
        dma_write(rx_irq_mask + q * 4, 0);
    foreach (q; 0 .. 16)
        dma_write(tx_irq_mask + q * 4, 0);
    dma_write(dma_irq_misc_mask, 0);
    dma_write(irq_control, dma_read(irq_control) & ~3u);
    dma_write(rx_irq_status, 0xff);
    dma_write(tx_irq_status, 0xffff);
    dma_write(misc_irq_status, 0x1fff);
}

bool allocate_rings()
{
    import urt.mem.alloc : alloc_zeroed, free, MemFlags;

    const rx_offset = tx_count * TxDescriptor.sizeof;
    auto buffers = alloc_zeroed((tx_count + rx_count) * buffer_bytes, dma_buffer_alignment);
    if (!buffers.ptr)
        return false;
    auto memory = alloc_zeroed(rx_offset + rx_count * uint.sizeof, 64, MemFlags.dma);
    if (!memory.ptr)
    {
        free(buffers);
        return false;
    }
    auto bytes = cast(ubyte*)memory.ptr;
    _tx_ring = cast(TxDescriptor*)bytes;
    _rx_ring = cast(uint*)(bytes + rx_offset);
    _buffers = cast(ubyte[buffer_bytes]*)buffers.ptr;
    dma_prepare_rx(_buffers + tx_count, rx_count * buffer_bytes);
    foreach (i; 0 .. rx_count)
        _rx_ring[i] = dma_address(_buffers + tx_count + i);
    return true;
}
