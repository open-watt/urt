// The QPIC NAND controller, driven through its BAM DMA engine. See Linux's qcom_nandc.c and bam_dma.c.
//
// Only NAND_CTRL answers a direct read. An access to the other registers hangs the CPU, so command descriptors carry them.
module urt.driver.qualcomm.nand;

version (IPQ6010):

import urt.attribute : critical;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable, irq_line_set_priority;
import urt.driver.nand;
import urt.mem.alloc : alloc_zeroed, MemFlags;
import urt.time : get_time, msecs;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:


bool nand_hw_open(out NandGeometry geometry)
{
    if (!_dma)
        _dma = cast(Arena*)alloc_zeroed(Arena.sizeof, Arena.alignof, MemFlags.dma).ptr;
    if (!_dma || !clocks_on() || (bam[bam_control] & 3) != bam_enable || (volatileLoad(nand_control) & nand_bam_mode) == 0)
        return false;
    if (!start_pipe(command_pipe, _dma.command_ring[], false) || !start_pipe(data_pipe, _dma.data_ring[], true) ||
        !start_pipe(program_pipe, _dma.program_ring[], false))
        return false;
    _command_tail = _data_tail = _program_tail = 0;

    Chain chain;
    chain.write(nand_address0, 0);
    chain.write(nand_address1, 0);
    chain.write(nand_chip_select, 0);
    chain.write(nand_command, op_fetch_id);
    chain.end_group(desc_command);
    chain.write(nand_execute, 1);
    chain.end_group(desc_command | desc_wait);
    chain.read(nand_status, 0);
    chain.read(nand_id, 1);
    chain.end_group(desc_command | desc_interrupt);
    if (!chain.run())
        return false;
    if ((_dma.results[0] & (status_error | status_protection)) || !geometry_of(_dma.results[1], geometry) || !shorten_waits())
        return false;

    irq_handler_set(bam_irq, &interrupt);
    irq_line_set_priority(bam_irq, 0xa0);
    irq_line_enable(bam_irq);
    bam[bam_irq_mask] = 1 << command_pipe | 1 << data_pipe;
    bam.pipe(command_pipe, pipe_irq_enable, pipe_irq_done | pipe_irq_error);
    bam.pipe(data_pipe, pipe_irq_enable, pipe_irq_done | pipe_irq_error);
    return true;
}

void nand_hw_submit(ref NandOperation operation, uint page, ubyte[] data)
{
    immutable corrected = data.length != 0;
    _writing = false;
    _programming = false;
    _destination = data;
    _codewords = data.length > tail_size ? codewords : 1;
    immutable whole = _codewords == codewords;

    Chain chain;
    chain.write(nand_address0, page << 16 | (whole ? 0 : (codewords - 1) * raw_codeword));
    chain.write(nand_address1, page >> 16);
    chain.write(nand_chip_select, 0);
    chain.write(nand_config0, !corrected ? raw_config0 : whole ? ecc_config0 : ecc_config0 & ~codewords_mask);
    chain.write(nand_config1, corrected ? ecc_config1 : raw_config1);
    chain.write(nand_ecc_config, corrected ? ecc_bch_config : ecc_disabled);
    chain.write(nand_ecc_buffer, 0x203);
    chain.write(nand_erased_config, erased_detect_reset | erased_detect_mask_ecc);
    chain.write(nand_erased_config, erased_detect_mask_ecc);
    immutable length = corrected ? user_codeword : raw_codeword;
    chain.write(nand_read_location, read_location_last | length << 16);
    foreach (uint i; 0 .. _codewords)
    {
        chain.write(nand_command, corrected ? op_read_ecc : op_read_raw);
        chain.end_group(desc_command);
        chain.write(nand_execute, 1);
        chain.end_group(desc_command | desc_wait);
        chain.read(nand_status, i * 3);
        chain.read(nand_buffer_status, i * 3 + 1);
        chain.read(nand_erased_status, i * 3 + 2);
        chain.end_group(desc_command | (i + 1 == _codewords ? desc_interrupt : 0));

        _dma.data_ring[_data_tail] = Descriptor(dma_address(&_dma.data[i * length]), cast(ushort)length, i + 1 == _codewords ? desc_interrupt : 0);
        _data_tail = (_data_tail + 1) % ring_entries;
    }

    auto guard = irq_critical();
    _operation = &operation;
    barrier();
    bam.pipe(data_pipe, pipe_event, _data_tail * cast(uint)Descriptor.sizeof);
    chain.start();
}

void nand_hw_program(ref NandOperation operation, uint page, const(ubyte)[] data)
{
    _dma.data[0 .. data.length] = data[];
    _dma.data[data.length .. $] = 0xFF;

    Chain chain;
    chain.write(nand_address0, page << 16);
    chain.write(nand_address1, page >> 16);
    chain.write(nand_chip_select, 0);
    chain.write(nand_config0, ecc_config0);
    chain.write(nand_config1, ecc_config1);
    chain.write(nand_ecc_config, ecc_bch_config);
    chain.write(nand_ecc_buffer, 0x203);
    foreach (uint i; 0 .. codewords)
    {
        chain.execute(op_program, i);
        _dma.program_ring[_program_tail] = Descriptor(dma_address(&_dma.data[i * user_codeword]), user_codeword, desc_end_of_transfer);
        _program_tail = (_program_tail + 1) % ring_entries;
    }
    _programming = true;
    start_write(operation, chain, codewords);
}

void nand_hw_erase(ref NandOperation operation, uint page)
{
    Chain chain;
    chain.write(nand_address0, page);
    chain.write(nand_address1, 0);
    chain.write(nand_chip_select, 0);
    chain.write(nand_config0, raw_config0);
    chain.write(nand_config1, raw_config1);
    chain.write(nand_ecc_config, ecc_disabled);
    chain.execute(op_erase, 0);
    _programming = false;
    start_write(operation, chain, 1);
}

bool nand_hw_abort(ref NandOperation operation)
{
    auto guard = irq_critical();
    if (_operation !is &operation || finish_if_done(false))
        return false;
    irq_line_disable(bam_irq);
    _operation = null;
    nand_complete(operation, NandError.stalled, 0, 0, false);
    return true;
}


private:

// RouterBOOT waits 8 clocks in every step of the byte loops, four times what the NAND parts need.
bool shorten_waits()
{
    Chain read;
    foreach (uint i; 0 .. loop_wait_masks.length)
        read.read(nand_loop_steps + i * 4, i);
    read.end_group(desc_command | desc_interrupt);
    if (!read.run())
        return false;
    Chain write;
    foreach (uint i, mask; loop_wait_masks)
        write.write(nand_loop_steps + i * 4, (_dma.results[i] & ~mask) | (mask / 0xF * 2));
    write.end_group(desc_command | desc_interrupt);
    return write.run();
}

struct Element
{
    uint address, data, mask, reserved;
}

struct Descriptor
{
    uint address;
    ushort length, flags;
}

enum uint ring_entries = 32, max_elements = 48, max_results = 12;
enum uint codewords = 4, user_codeword = 516, raw_codeword = 528, marker_offset = 464;
enum uint tail_size = 2048 - (codewords - 1) * user_codeword;

struct Arena
{
    align(64) Descriptor[ring_entries] command_ring;
    align(64) Descriptor[ring_entries] data_ring;
    align(64) Descriptor[ring_entries] program_ring;
    align(64) Element[max_elements] elements;
    align(64) uint[max_results] results;
    align(64) ubyte[codewords * user_codeword] data;
}

struct Bam
{
nothrow @nogc:
    uint opIndex(uint offset) const
        => volatileLoad(cast(uint*)(bam_base + offset));

    void opIndexAssign(uint value, uint offset) const
    {
        volatileStore(cast(uint*)(bam_base + offset), value);
    }

    uint pipe(uint index, uint offset) const
        => this[index * pipe_stride + offset];

    void pipe(uint index, uint offset, uint value) const
    {
        this[index * pipe_stride + offset] = value;
    }
}

enum Bam bam = Bam();

// Builds command descriptors in the ring; a descriptor covers the elements added since the previous one.
struct Chain
{
nothrow @nogc:
    void write(uint register, uint value)
    {
        add(Element(register_window + register, value, uint.max, 0));
    }

    void read(uint register, uint result)
    {
        _dma.results[result] = uint.max;
        add(Element(element_read | register_window + register, dma_address(&_dma.results[result]), 0, 0));
    }

    // Runs a command that returns no data, then records and clears its status.
    void execute(uint command, uint result, bool last = false)
    {
        write(nand_command, command);
        end_group(desc_command);
        write(nand_execute, 1);
        end_group(desc_command | desc_wait);
        read(nand_status, result);
        write(nand_status, status_ready);
        write(nand_read_status, read_status_clear);
        end_group(desc_command | (last ? desc_interrupt : 0));
    }

    void end_group(uint flags)
    {
        _dma.command_ring[_command_tail] = Descriptor(dma_address(&_dma.elements[_first]), cast(ushort)((_count - _first) * Element.sizeof), cast(ushort)flags);
        _command_tail = (_command_tail + 1) % ring_entries;
        _first = _count;
    }

    void start()
    {
        barrier();
        bam.pipe(command_pipe, pipe_event, _command_tail * cast(uint)Descriptor.sizeof);
        barrier();
    }

    // Starts a command chain and polls for its end, for use before the interrupt is on.
    bool run()
    {
        start();
        immutable deadline = get_time() + 10.msecs;
        while (!pipe_idle(command_pipe, _command_tail))
        {
            if (get_time() >= deadline)
                return false;
        }
        barrier();
        return true;
    }

private:
    uint _count, _first;

    void add(Element element)
    {
        _dma.elements[_count++] = element;
    }
}

enum uint* nand_control = cast(uint*)0x079B_0F00;
enum uint nand_bam_mode = 1 << 0;
enum uint register_window = 0x3_0000, element_read = 1 << 24;

enum uint nand_command = 0x00, nand_address0 = 0x04, nand_address1 = 0x08, nand_chip_select = 0x0C, nand_execute = 0x10;
enum uint nand_status = 0x14, nand_buffer_status = 0x18, nand_config0 = 0x20, nand_config1 = 0x24, nand_ecc_config = 0x28, nand_id = 0x40, nand_read_status = 0x44;
enum uint nand_erased_config = 0xE8, nand_erased_status = 0xEC, nand_ecc_buffer = 0xF0, nand_read_location = 0xF20;

// Each register packs two transfer steps, a write step above a read step, with the wait count in bits 13:10 of each.
// These four hold the two steps of the read byte loop, then the two of the write byte loop.
enum uint nand_loop_steps = 0x7074;
immutable uint[4] loop_wait_masks = [0xF << 10, 0xF << 10, 0xF << 26, 0xF << 26];

enum uint page_access = 1 << 4 | 1 << 5;
enum uint op_read_raw = 0x2 | page_access, op_read_ecc = 0x3 | page_access, op_fetch_id = 0xB;
enum uint op_program = 0x6 | page_access, op_erase = 0xA | page_access, op_check_status = 0xC;
enum uint status_ready = 1 << 5, status_device_error = 1 << 16, read_status_clear = 0xC0;
enum uint status_error = 1 << 4, status_protection = 1 << 8, buffer_uncorrectable = 1 << 8, buffer_corrected_mask = 0x1F;
enum uint codeword_erased = 1 << 6 | 1 << 4, erased_detect_reset = 1 << 0, erased_detect_mask_ecc = 1 << 1;
enum uint read_location_last = 1u << 31;

// A codeword holds 516 user bytes with a bad-block byte inside them, 7 bytes of 4-bit BCH and 4 spare. Five address cycles.
enum uint ecc_config0 = 1u << 31 | 5 << 27 | 4 << 23 | 7 << 19 | user_codeword << 9 | (codewords - 1) << 6;
enum uint codewords_mask = 7 << 6;
enum uint ecc_config1 = 1 << 27 | 2 << 17 | (marker_offset + 1) << 6 | 7 << 2;
enum uint ecc_bch_config = 1 << 30 | user_codeword << 16 | 7 << 8;
enum uint raw_config0 = 5 << 27 | raw_codeword << 9;
enum uint raw_config1 = 2 << 17 | 1 << 16 | 17 << 6 | 7 << 2 | ecc_disabled;
enum uint ecc_disabled = 1 << 0;

enum size_t bam_base = 0x0798_4000;
enum uint bam_irq = 32 + 146;
enum uint bam_control = 0x0, bam_enable = 1 << 1, bam_irq_mask = 0x3004;
enum uint program_pipe = 0, data_pipe = 1, command_pipe = 2, pipe_stride = 0x1000;
enum uint pipe_control = 0x13000, pipe_reset = 0x13004, pipe_irq_status = 0x13010, pipe_irq_clear = 0x13014, pipe_irq_enable = 0x13018;
enum uint pipe_offset = 0x13800, pipe_event = 0x13818, pipe_ring = 0x1381C, pipe_ring_size = 0x13820;
enum uint pipe_enable = 1 << 1, pipe_to_memory = 1 << 3, pipe_system_mode = 1 << 5, pipe_lock_group = 0x1F << 16;
enum uint pipe_irq_done = 1 << 0, pipe_irq_error = 1 << 4;
enum uint desc_interrupt = 1 << 15, desc_end_of_transfer = 1 << 14, desc_wait = 1 << 12, desc_command = 1 << 11;

__gshared Arena* _dma;
__gshared NandOperation* _operation;
__gshared ubyte[] _destination;
__gshared uint _codewords;
__gshared bool _writing, _programming;
__gshared uint _command_tail, _data_tail, _program_tail;

extern(C) extern __gshared uint ipq6010_dma_bias;

uint dma_address(const(void)* address)
{
    immutable physical = cast(uint)cast(size_t)address;
    return physical < 0x4000_0000 ? physical + ipq6010_dma_bias : physical;
}

@critical void barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

// RouterBOOT leaves the controller's clocks running after it loads from NAND, but not necessarily after a network boot.
bool clocks_on()
{
    enum uint[2] branches = [0x0185_7020, 0x0185_7024];
    enum uint branch_enable = 1 << 0, branch_off = 1u << 31;
    immutable deadline = get_time() + 1.msecs;
    foreach (address; branches)
    {
        auto branch = cast(uint*)address;
        volatileStore(branch, volatileLoad(branch) | branch_enable);
        while (volatileLoad(branch) & branch_off)
        {
            if (get_time() >= deadline)
                return false;
        }
    }
    return true;
}

// Every write ends with the device's own status, which reports a failed program or erase.
void start_write(ref NandOperation operation, ref Chain chain, uint steps)
{
    chain.execute(op_check_status, steps, true);
    _writing = true;
    _destination = null;
    _codewords = steps + 1;

    auto guard = irq_critical();
    _operation = &operation;
    barrier();
    // Signalling the pipe without new descriptors would replay the whole ring.
    if (_programming)
        bam.pipe(program_pipe, pipe_event, _program_tail * cast(uint)Descriptor.sizeof);
    chain.start();
}

bool start_pipe(uint pipe, Descriptor[] ring, bool to_memory)
{
    immutable lock_group = bam.pipe(pipe, pipe_control) & pipe_lock_group;
    bam.pipe(pipe, pipe_reset, 1);
    barrier();
    bam.pipe(pipe, pipe_reset, 0);
    barrier();
    if (bam.pipe(pipe, pipe_offset) & 0xFFFF)
        return false;
    bam.pipe(pipe, pipe_irq_enable, 0);
    bam.pipe(pipe, pipe_ring, dma_address(ring.ptr));
    bam.pipe(pipe, pipe_ring_size, cast(uint)(ring.length * Descriptor.sizeof));
    barrier();
    immutable control = pipe_enable | pipe_system_mode | (to_memory ? pipe_to_memory : 0);
    bam.pipe(pipe, pipe_control, lock_group | control);
    barrier();
    return (bam.pipe(pipe, pipe_control) & control) == control;
}

@critical bool pipe_idle(uint pipe, uint tail)
    => (bam.pipe(pipe, pipe_offset) & 0xFFFF) == tail * Descriptor.sizeof;

// Bytes two and four of the ID give the density, then the page and block sizes.
bool geometry_of(uint id, out NandGeometry geometry)
{
    immutable density = id >> 8 & 0xFF, layout = id >> 24;
    if (density != 0xA1 && density != 0xF1)
        return false;
    geometry.page_size = 1024 << (layout & 3);
    geometry.tail_size = tail_size;
    geometry.pages_per_block = (64 * 1024 << (layout >> 4 & 3)) / geometry.page_size;
    geometry.blocks = 128 * 1024 * 1024 / geometry.block_size;
    return geometry.page_size == 2048;
}

@critical void interrupt(uint)
{
    bam.pipe(data_pipe, pipe_irq_clear, bam.pipe(data_pipe, pipe_irq_status));
    bam.pipe(command_pipe, pipe_irq_clear, bam.pipe(command_pipe, pipe_irq_status));
    barrier();
    finish_if_done(true);
}

@critical bool finish_if_done(bool in_interrupt)
{
    NandOperation* operation = _operation;
    if (!operation || !pipe_idle(command_pipe, _command_tail) || !pipe_idle(data_pipe, _data_tail) ||
        (_programming && !pipe_idle(program_pipe, _program_tail)))
        return false;
    barrier();
    if (_writing)
        return finish_write(*operation, in_interrupt);

    NandError error;
    uint corrected;
    foreach (uint i; 0 .. _codewords)
    {
        immutable status = _dma.results[i * 3], buffer = _dma.results[i * 3 + 1], erased = _dma.results[i * 3 + 2];
        ubyte[] user = _destination.length ? _destination[i * user_codeword .. i + 1 == _codewords ? $ : (i + 1) * user_codeword] : null;
        if (status & status_protection)
            error = NandError.bus;
        else if (user.length && (status & status_error) && (buffer & buffer_uncorrectable))
        {
            // An erased codeword has no valid parity, but the controller recognises one.
            if ((erased & codeword_erased) == codeword_erased)
                user[] = 0xFF;
            else if (error == NandError.none)
                error = NandError.uncorrectable;
        }
        else if (status & status_error)
            error = NandError.bus;
        else if (user.length)
        {
            user[] = _dma.data[i * user_codeword .. i * user_codeword + user.length];
            immutable bits = buffer & buffer_corrected_mask;
            corrected = bits > corrected ? bits : corrected;
        }
    }
    immutable marker = _destination.length ? 0xFF : _dma.data[marker_offset];
    _operation = null;
    nand_complete(*operation, error, corrected, cast(ubyte)marker, in_interrupt);
    return true;
}

@critical bool finish_write(ref NandOperation operation, bool in_interrupt)
{
    uint status;
    foreach (i; 0 .. _codewords)
        status |= _dma.results[i];
    // Only the final status read reports the device's verdict.
    immutable last = _dma.results[_codewords - 1];
    immutable failed = (status & status_error) || (last & status_device_error);
    immutable refused = (status & status_protection) || !(last & status_ready);
    _operation = null;
    nand_complete(operation, refused ? NandError.bus : failed ? NandError.rejected : NandError.none, 0, 0xFF, in_interrupt);
    return true;
}
