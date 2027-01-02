// The descriptor rings of the radio hardware, per Linux's ath11k hal.c. Positions count words, not entries.
module urt.driver.ipq6010.ring;

import urt.driver.qualcomm.dma : barrier;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum size_t radio_registers = 0x0c00_0000;

// One side fills the ring and the other empties it. The hardware writes its own position to memory at `mark`.
struct Ring
{
nothrow @nogc:

    uint* memory;
    uint entries, words;
    uint at;

    // A ring that we fill. The hardware signals once it has taken `batch` entries, or `delay` microseconds after the last.
    void start_ours(size_t registers, size_t positions, uint* mark, uint batch, uint delay)
    {
        start(registers, positions, mark);
        write(registers + 0x08, words);
        if (mark)
        {
            write(registers + 0x1c, address(mark));
            write(registers + 0x20, 0);
        }
        write(registers + 0x30, delay << 16 | batch * words);
        write(registers + 0x34, 0);
        write(registers + 0x10, 1 << 6 | 1 << 1);
        _ours = cast(uint*)positions;
    }

    // A ring that the hardware fills.
    void start_theirs(size_t registers, size_t positions, uint* mark, uint batch, uint delay, uint id)
    {
        start(registers, positions, mark);
        write(registers + 0x08, id << 8 | words);
        write(registers + 0x14, address(mark));
        write(registers + 0x18, 0);
        write(registers + 0x24, delay / 8 << 16 | batch * words);
        write(registers + 0x10, 1 << 6);
        _ours = cast(uint*)(positions + 4);
    }

    // A ring that the firmware sets up. Both positions are in memory.
    void start_shared(uint* mark, uint* ours)
    {
        clear(mark);
        _ours = ours;
        volatileStore(ours, 0);
    }

    uint* entry()
        => memory + at;

    void advance()
    {
        at = next;
    }

    // Whether there is room in a ring that we fill.
    bool room()
        => next != volatileLoad(_mark);

    // How many entries fit in a ring that we fill.
    uint free()
        => (volatileLoad(_mark) + entries * words - at - words) % (entries * words) / words;

    // Whether there is an entry in a ring that the hardware fills.
    bool waiting()
    {
        const any = at != volatileLoad(_mark);
        barrier();
        return any;
    }

    // Passes the entries that we advanced over to the hardware.
    void publish()
    {
        barrier();
        volatileStore(_ours, at);
    }


private:

    uint* _mark, _ours;

    uint next() const
        => at + words == entries * words ? 0 : at + words;

    void start(size_t registers, size_t positions, uint* mark)
    {
        clear(mark);
        write(registers, address(memory));
        write(registers + 0x04, entries * words << 8);
        write(positions, 0);
        write(positions + 4, 0);
    }

    void clear(uint* mark)
    {
        _mark = mark;
        at = 0;
        memory[0 .. entries * words] = 0;
        if (mark)
            volatileStore(mark, 0);
        barrier();
    }
}

uint address(const(void)* memory)
    => cast(uint)cast(size_t)memory;

void write(size_t register, uint value)
{
    volatileStore(cast(uint*)register, value);
}

uint read(size_t register)
    => volatileLoad(cast(uint*)register);
