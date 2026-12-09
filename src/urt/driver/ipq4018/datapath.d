module urt.driver.ipq4018.datapath;

import urt.driver.ethernet : EthReadyCallback, eth_max_frame;
import urt.driver.irq : irq_handler_set, irq_line_enable, irq_line_set_priority;
import urt.driver.ipq4018.ess : ess_read, ess_write, mac_enable, mac_status_register;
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

alias BootFrameTest = bool function(scope const(ubyte)[] frame) nothrow @nogc;

void set_boot_frame_test(BootFrameTest test)
{
    _boot_frame_test = test;
}

bool start_dma(const ref GenericTimer)
{
    if (!_buffers && (!discover_boot_rings() || !allocate_rings()))
        return false;
    stop_dma();
    reset_dma_interrupts();
    _rx_tail = rx_consumer();
    if (_rx_tail >= _rx_count)
        return false;
    dma_write(rx_software_consumer + _rx_queue * 4, _rx_tail);
    dma_write(rx_index + _rx_queue * 4, (_rx_tail - 1) & (_rx_count - 1));
    const selection = _rx_queue * 0x1111_1111u;
    dma_write(rss_type, 1);
    dma_write(rss_default, _rx_queue);
    dma_write(rss_priority, selection);
    foreach (i; 0 .. 16)
        dma_write(rss_table + i * 4, selection);
    dma_write(tx_control, _boot_tx_control | tx_enable);
    dma_write(rx_control, _boot_rx_control);

    const cpu_status = mac_status_register(0);
    ess_write(cpu_status, ess_read(cpu_status) | mac_enable);
    irq_handler_set(rx_irq + _rx_queue, &rx_interrupt);
    irq_line_set_priority(rx_irq + _rx_queue, 0xa0);
    irq_line_enable(rx_irq + _rx_queue);
    dma_write(rx_irq_mask + _rx_queue * 4, 1);
    return true;
}

size_t poll_rx(scope ubyte[] frame, out bool consumed, out bool)
{
    if (!_using_owned && _tx_started)
        hand_over_when_idle();
    dma_write(rx_irq_status, 1u << _rx_queue);
    const consumer = rx_consumer();
    if (consumer >= _rx_count || consumer == _rx_tail)
        return 0;
    barrier();

    auto buffer = _buffers[_tx_count + _rx_tail][0 .. _boot_rx_buffer_size];
    bool owned = _using_owned;
    if (owned && _rx_overlap)
        owned = rrd_valid(buffer);
    if (!owned)
        buffer = (cast(ubyte*)_boot_rx_ring[_rx_tail])[0 .. _boot_rx_buffer_size];
    const valid = rrd_valid(buffer);
    const count = valid ? rrd_count(buffer) : 1;
    const length = rrd_length(buffer);
    if (count > ((consumer - _rx_tail) & (_rx_count - 1)))
        return 0;

    consumed = true;
    size_t received;
    if (valid && count == 1 && length >= 14 && length <= eth_max_frame && length <= frame.length && rx_header_bytes + length <= buffer.length)
    {
        frame[0 .. length] = buffer[rx_header_bytes .. rx_header_bytes + length];
        received = length;
    }
    const released = count ? count : 1;
    if (_rx_overlap)
    {
        // Pending packets and prefetched addresses can span the change of base.
        if (owned)
            rrd_clear(buffer);
        _rx_overlap -= released < _rx_overlap ? released : _rx_overlap;
    }
    barrier();
    _rx_tail = (_rx_tail + released) & (_rx_count - 1);
    dma_write(rx_software_consumer + _rx_queue * 4, _rx_tail);
    dma_write(rx_index + _rx_queue * 4, (_rx_tail - 1) & (_rx_count - 1));
    return received;
}

bool tx_stalled(const ref GenericTimer) => false;

bool transmit(const ref GenericTimer, uint, scope const(ubyte)[] frame)
{
    if (!_using_owned && _tx_started)
        hand_over_when_idle();
    const offset = _tx_queue * 4;
    const indices = dma_read(tx_index + offset);
    const consumer = indices >> 16;
    const head = indices & 0xffff;
    const next = (head + 1) & (_tx_count - 1);
    if (head >= _tx_count || consumer >= _tx_count || next == consumer || (!_using_owned && _tx_started))
        return false;

    auto buffer = _buffers[head][];
    buffer[0 .. frame.length] = frame[];
    const length = frame.length < 60 ? 60 : frame.length;
    buffer[frame.length .. length] = 0;
    const descriptor = TxDescriptor(cast(ushort)length, 0, tx_eop, dma_address(buffer.ptr), _tx_destination);
    _tx_ring[head] = descriptor;
    // EDMA can finish the current lap using the previously fetched base.
    if (!_using_owned || _tx_overlap)
    {
        _boot_tx_ring[head] = descriptor;
        if (_using_owned)
            --_tx_overlap;
        else
            _tx_started = true;
    }
    barrier();
    dma_write(tx_software_consumer + offset, consumer);
    dma_write(tx_index + offset, (indices & 0xffff_0000) | next);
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
enum uint ddr_start = 0x8000_0000;

struct TxDescriptor
{
    ushort length;
    ushort vlan;
    uint control;
    uint address;
    uint destination;
}

static assert(TxDescriptor.sizeof == 16);

__gshared TxDescriptor* _boot_tx_ring, _tx_ring;
__gshared uint* _boot_rx_ring, _rx_ring;
__gshared ubyte[buffer_bytes]* _buffers;
__gshared EthReadyCallback _ready;
__gshared BootFrameTest _boot_frame_test;
__gshared uint _tx_queue, _rx_queue, _tx_count, _rx_count, _rx_tail;
__gshared uint _boot_rx_buffer_size, _boot_rx_control, _boot_tx_control;
__gshared uint _tx_destination;
__gshared uint _tx_overlap, _rx_overlap;
__gshared bool _tx_started, _using_owned;

extern(C) extern immutable(ubyte) _text_start, _irq_stack_top, __ddr_end;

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

uint rx_consumer() => (dma_read(rx_index + _rx_queue * 4) >> 16) & 0xfff;

void rx_interrupt(uint)
{
    dma_write(rx_irq_status, 1u << _rx_queue);
    if (_ready)
        _ready();
}

void hand_over_when_idle()
{
    const indices = dma_read(tx_index + _tx_queue * 4);
    if ((indices >> 16) != (indices & 0xffff))
        return;
    dma_write(tx_ring_base + _tx_queue * 4, dma_address(_tx_ring));
    dma_write(rx_ring_base + _rx_queue * 4, dma_address(_rx_ring));
    _tx_overlap = _tx_count;
    _rx_overlap = 2 * _rx_count;
    _using_owned = true;
}

void stop_dma()
{
    dma_write(rx_control, 0);
    dma_write(tx_control, dma_read(tx_control) & ~tx_enable);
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
    import urt.mem.alloc : alloc_zeroed, MemFlags;

    const rx_offset = _tx_count * TxDescriptor.sizeof;
    const data_offset = (rx_offset + _rx_count * uint.sizeof + 63) & ~63;
    auto memory = alloc_zeroed(data_offset + (_tx_count + _rx_count) * buffer_bytes, 64, MemFlags.dma);
    if (!memory.ptr)
        return false;
    auto bytes = cast(ubyte*)memory.ptr;
    _tx_ring = cast(TxDescriptor*)bytes;
    _rx_ring = cast(uint*)(bytes + rx_offset);
    _buffers = cast(ubyte[buffer_bytes]*)(bytes + data_offset);
    foreach (i; 0 .. _rx_count)
        _rx_ring[i] = dma_address(_buffers + _tx_count + i);
    return true;
}

// The bootloader's live TX queue is the one whose last frame passes the board's test.
bool discover_boot_rings()
{
    const tx_size = dma_read(tx_ring_size) & 0xffff;
    if (tx_size < 2 || (tx_size & (tx_size - 1)))
        return false;
    foreach (queue; 0 .. 16)
    {
        const offset = queue * 4;
        const base = dma_read(tx_ring_base + offset);
        const indices = dma_read(tx_index + offset);
        const consumer = indices >> 16;
        if ((base & 15) || consumer >= tx_size || consumer != (indices & 0xffff) || !boot_dma_memory(base, tx_size * TxDescriptor.sizeof))
            continue;
        auto ring = cast(TxDescriptor*)base;
        if (!boot_frame_matches(ring[(consumer - 1) & (tx_size - 1)]))
            continue;
        _boot_tx_ring = ring;
        _boot_tx_control = dma_read(tx_control);
        _tx_queue = queue;
        _tx_count = tx_size;
        break;
    }
    if (!_boot_tx_ring)
        return false;

    const rx_size = dma_read(rx_ring_size);
    _rx_count = rx_size & 0xfff;
    _boot_rx_buffer_size = rx_size >> 16;
    if (_rx_count < 2 || (_rx_count & (_rx_count - 1)) || _boot_rx_buffer_size < rx_header_bytes + 60 || _boot_rx_buffer_size > buffer_bytes)
    {
        _boot_tx_ring = null;
        return false;
    }

    const control = dma_read(rx_control);
    const preferred = dma_read(rss_default) & 7;
    foreach (i; 0 .. 8)
    {
        const queue = (preferred + i) & 7;
        if ((control & 0xff00) && !(control & (rx_enable << queue)))
            continue;
        const base = dma_read(rx_ring_base + queue * 4);
        if ((base & 3) || !boot_dma_memory(base, _rx_count * uint.sizeof))
            continue;
        auto ring = (cast(uint*)base)[0 .. _rx_count];
        if (!valid_boot_rx_buffers(ring))
            continue;
        _boot_rx_ring = ring.ptr;
        _rx_queue = queue;
        _boot_rx_control = (control & ~0xff00u) | (rx_enable << queue);
        return true;
    }
    _boot_tx_ring = null;
    return false;
}

bool valid_boot_rx_buffers(const(uint)[] ring)
{
    foreach (address; ring)
        if ((address & 3) || !boot_dma_memory(address, _boot_rx_buffer_size))
            return false;
    return true;
}

bool boot_dma_memory(uint address, size_t length)
{
    const end = ulong(address) + length;
    return address >= ddr_start && end <= cast(uint)&__ddr_end && (address >= cast(uint)&_irq_stack_top || end <= cast(uint)&_text_start);
}

bool boot_frame_matches(ref const TxDescriptor descriptor)
{
    if (!_boot_frame_test || !(descriptor.control & tx_eop) || descriptor.length < 14 || descriptor.length > eth_max_frame || !boot_dma_memory(descriptor.address, descriptor.length))
        return false;
    return _boot_frame_test((cast(const(ubyte)*)descriptor.address)[0 .. descriptor.length]);
}
