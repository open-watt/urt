// The IPQ4018 radio driver over a model of its radio, which can answer late, go quiet or refuse a reset.
module fixture;

import model.line : Registers;
import urt.driver.ipq4018.firmware : board_data_length;
import urt.driver.ipq4018.radio : RadioBoot, RadioImages, RadioSink;
import urt.driver.posix.alloc : live;
import urt.driver.qualcomm.timer : GenericTimer, now;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

uint mmio_read(size_t addr)
{
    run_radio();
    if (addr >= host_memory)
        return *cast(uint*)addr;
    if (addr == indicator)
        return 2;
    if (addr == core_id)
        return wrong_core ? 7 : 0;
    if (addr == halt + 4)
        return 1;
    if (addr >= pipes && addr < pipes + channels.length * 0x400)
    {
        auto c = &channels[(addr - pipes) / 0x400];
        switch ((addr - pipes) % 0x400)
        {
        case 0x3c: return c.source_write;
        case 0x40: return c.destination_write;
        case 0x44: return c.source_read;
        case 0x48: return c.destination_read;
        default: break;
        }
    }
    return regs.get(addr);
}

void mmio_write(size_t addr, uint value)
{
    if (addr >= host_memory)
    {
        *cast(uint*)addr = value;
        return;
    }
    regs.set(addr, value);
    if (addr == resets && (value & 0x3c))
        reset_radio();
    if (addr < pipes || addr >= pipes + channels.length * 0x400)
        return;
    auto c = &channels[(addr - pipes) / 0x400];
    switch ((addr - pipes) % 0x400)
    {
    case 0x00: c.source = value; break;
    case 0x04: c.source_entries = value; break;
    case 0x08: c.destination = value; break;
    case 0x0c: c.destination_entries = value; break;
    case 0x3c: c.source_write = value; due = now + latency; break;
    case 0x40: c.destination_write = value; break;
    default: break;
    }
}

int main()
{
    calibration[6] = 2;
    idle = live;
    late_answers();
    silent_setup();
    silent_firmware();
    refused_reset();

    import core.stdc.stdio : printf;
    printf("IPQ4018 radio driver passed\n");
    return 0;
}


private:

alias Step = RadioBoot.Step;

// What a turn may take, in nanoseconds.
enum ulong longest_turn = 200_000;

enum size_t host_memory = 0x1000_0000;
enum size_t resets = 0x0181_f008, halt = 0x0195_2000, core_id = 0x0a08_2030, pipes = 0x0a04_a000, indicator = 0x0a04_f00c;
enum uint interest = 0x800, interconnect = 0x1000, pipe_table = 0x2000, service_table = 0x3000;
enum uint radio_memory = 0x10_0000;     // where the radio's diagnostic pipe shows its memory

struct Channel
{
    uint source, source_entries, source_read, source_write;
    uint destination, destination_entries, destination_read, destination_write;
}

struct Message
{
    uint pipe, length;
    uint[48] words;
}

__gshared Registers regs;
__gshared Channel[12] channels;
__gshared uint[0x1000] memory;
__gshared Message[8] outbox;
__gshared uint queued, delivered, runs;
__gshared ulong due, latency;
__gshared bool started, quiet, wrong_core;

__gshared RadioBoot boot;
__gshared int idle;     // allocations while the radio holds none
__gshared ubyte[board_data_length] calibration, board;
static immutable ubyte[36] firmware = [
    'Q', 'C', 'A', '-', 'A', 'T', 'H', '1', '0', 'K', 0, 0,
    3, 0, 0, 0, 4, 0, 0, 0, 1, 2, 3, 4,
    4, 0, 0, 0, 4, 0, 0, 0, 5, 6, 7, 8,
];

ref uint cell(uint offset) => memory[offset / 4];

void* locate(uint address)
    => address >= host_memory ? cast(void*)size_t(address) : cast(void*)memory.ptr + (address - radio_memory);

void reset_radio()
{
    channels[] = Channel.init;
    memory[] = 0;
    cell(interest + 62 * 4) = 0x40_0000 + interconnect;
    cell(interconnect) = 0x40_0000 + pipe_table;
    cell(interconnect + 4) = 0x40_0000 + service_table;
    cell(interconnect + 32) = 0xff;
    cell(interest + 51 * 4) = 0x100;
    queued = delivered = runs = 0;
    started = false;
}

void run_radio()
{
    if (quiet || now < due)
        return;
    foreach (uint pipe, ref c; channels)
    {
        while (c.source_read != c.source_write)
        {
            const entry = cast(const(uint)*)size_t(c.source) + c.source_read * 2;
            const length = entry[1] & 0xffff;
            if (pipe == 7)
            {
                if (!deliver(pipe, locate(entry[0]), length))
                    break;
            }
            else
                answer(pipe, cast(const(uint)*)locate(entry[0]));
            c.source_read = (c.source_read + 1) % c.source_entries;
        }
    }
    while (delivered != queued)
    {
        auto message = &outbox[delivered % outbox.length];
        if (!deliver(message.pipe, message.words.ptr, message.length))
            break;
        ++delivered;
    }
}

bool deliver(uint pipe, const(void)* data, uint length)
{
    auto c = &channels[pipe];
    if (c.destination_read == c.destination_write)
        return false;
    auto entry = cast(uint*)size_t(c.destination) + c.destination_read * 2;
    locate(entry[0])[0 .. length] = data[0 .. length];
    entry[1] = length;
    c.destination_read = (c.destination_read + 1) % c.destination_entries;
    return true;
}

void reply(uint pipe, scope const(uint)[] words, uint length)
{
    assert(queued - delivered < outbox.length);
    auto message = &outbox[queued++ % outbox.length];
    message.pipe = pipe;
    message.length = length;
    message.words[] = 0;
    message.words[0 .. words.length] = words[];
}

void event(uint id, uint first, uint count)
{
    const uint[4] words = [2 | (4 + count * 4) << 16, 0, id, first];
    reply(2, words, 12 + count * 4);
}

void answer(uint pipe, const(uint)* words)
{
    if (pipe == 0 && !started)
    {
        const uint[1] board_address = [0x0050_0000], board_id = [16 << 10], accepted = [0];
        const uint[3] ready = [0, 0, 1 | 1000 << 16];
        switch (words[0])
        {
        case 1:
            started = true;
            reply(1, ready, 16);
            break;
        case 2:
            reply(1, board_address, 4);
            break;
        case 4:
            reply(1, runs++ ? accepted[] : board_id[], 4);
            break;
        case 8:
            reply(1, accepted, 12);
            break;
        default:
            break;
        }
    }
    else if (pipe == 0)
    {
        const service = words[2] >> 16;
        const uint[4] connected = [0, 0, 3 | service << 16, (service == 0x300 ? 1 : 2) << 8];
        if ((words[2] & 0xffff) == 2)
            reply(1, connected, 16);
        else
            event(0x8000, 0, 40);
    }
    else if (pipe == 3)
    {
        const uint[3] suspended = [0, 0, 6];
        if (words[2] == 0xa000)
            event(0x8001, 0, 0);
        else if (words[2] == 0x9005)
            event(0x9001, words[3], 1);
        else if (words[2] == 0x9055)
            reply(1, suspended, 12);
    }
    else if (pipe == 4 && (words[2] & 0xff) == 0)
    {
        const uint[3] version_ = [0, 0, 0];
        reply(5, version_, 12);
    }
}

bool start() => boot.start(0, RadioImages(firmware[], calibration[], board[]), RadioSink());

// Runs the driver until it reaches a step or settles, and returns the milliseconds that took.
ulong run_to(Step step)
{
    const began = now;
    foreach (_; 0 .. 10_000)
    {
        const before = now;
        const timer = GenericTimer.from_cpu();
        const delay = boot.advance(timer);
        assert(now - before <= longest_turn, "no turn waits for the radio");
        if (boot.step == step || boot.settled)
            break;
        now += delay * 1_000_000UL;
    }
    assert(boot.step == step);
    return (now - began) / 1_000_000;
}

void late_answers()
{
    assert(start());
    run_to(Step.configure);
    latency = 4_000_000;
    assert(run_to(Step.request) >= 11 * 4, "the set-up waits for all eleven transfers");
    latency = 0;
    assert(cell(pipe_table + 6 * 4) == 1 && cell(pipe_table + 9 * 4) == 2048 && cell(service_table) == 0x104);
    assert(cell(interconnect + 32) == 0xfe);
    assert(cell(interest + 64 * 4) == 0x6d8a_0001 && cell(interest + 51 * 4) == 0x110);
    run_to(Step.running);
    boot.stop();
    run_to(Step.stopped);
    assert(boot.reusable && live == idle, "a stopped radio holds no memory");
}

void silent_setup()
{
    assert(start());
    run_to(Step.configure);
    quiet = true;
    assert(run_to(Step.failed) < 100);
    assert(boot.error == "target configuration failed");
    assert(boot.reusable && live == idle);
    quiet = false;
}

void silent_firmware()
{
    assert(start());
    run_to(Step.running);
    quiet = true;
    const took = run_to(Step.failed);
    assert(took >= 3000 && took < 10_000);
    assert(boot.error == "firmware stopped answering");
    assert(boot.reusable && live == idle, "a reset radio gives its memory back");
    quiet = false;
    assert(start() && !boot.error);
    run_to(Step.running);
}

// The radio may still write to its memory, so the driver keeps it and the radio stays off.
void refused_reset()
{
    const held = live;
    assert(held > idle);
    quiet = wrong_core = true;
    run_to(Step.failed);
    assert(boot.error == "firmware stopped answering");
    assert(live == held && !boot.reusable);
    quiet = wrong_core = false;
    assert(!start() && live == held && boot.step == Step.failed);
}
