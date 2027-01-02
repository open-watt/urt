// The memory the boot loader shares out between the processors, per Linux's smem.c.
module urt.driver.ipq6010.smem;

import core.volatile : volatileLoad, volatileStore;

nothrow @nogc:

enum ushort host_apps = 0, host_wcss = 1, host_global = 0xfffe;

struct Partition
{
nothrow @nogc:

    ubyte[] memory;
    uint line;

    bool opCast(T : bool)() const
        => memory.ptr !is null;

    // The item's memory, or null while neither side has allocated it.
    ubyte[] find(ushort item)
    {
        size_t at = partition_header;
        for (const end = word(memory, free_low); at < end;)
        {
            if (!valid(at))
                return null;
            const size = word(memory, at + 4), padding = word(memory, at + 8);
            const start = at + entry_header + (padding >> 16);
            if (start > memory.length || size > memory.length - start || (padding & 0xffff) > size)
                return null;
            if (word(memory, at) >> 16 == item)
                return memory[start .. start + size - (padding & 0xffff)];
            at = start + size;
        }

        // Items the other side caches grow down from the end, each below its header.
        const header = (entry_header + line - 1) / line * line;
        at = memory.length;
        for (const end = word(memory, free_high); at > end;)
        {
            if (at < header || !valid(at - header))
                return null;
            at -= header;
            const size = word(memory, at + 4), padding = word(memory, at + 8) & 0xffff;
            if (size > at || padding > size)
                return null;
            if (word(memory, at) >> 16 == item)
                return memory[at - size .. at - padding];
            at -= size;
        }
        return null;
    }

    // Finds the item or allocates it. The caller holds the lock shared with the other processors.
    ubyte[] allocate(ushort item, uint size)
    {
        if (auto found = find(item))
            return found.length >= size ? found : null;
        const uint at = word(memory, free_low), padded = (size + 7) & ~7;
        const end = word(memory, free_high);
        if (at < partition_header || end > memory.length || at > end || entry_header + padded > end - at)
            return null;
        store(memory, at, canary | item << 16);
        store(memory, at + 4, padded);
        store(memory, at + 8, padded - size);
        store(memory, at + 12, 0);
        barrier();
        store(memory, free_low, at + entry_header + padded);
        barrier();
        return memory[at + entry_header .. at + entry_header + size];
    }


private:

    bool valid(size_t at)
        => at <= memory.length - entry_header && (word(memory, at) & 0xffff) == canary;
}

Partition find_partition(ubyte[] region, ushort a, ushort b)
{
    auto table = region[$ - 0x1000 .. $];
    if (word(table, 0) != 0x434f_5424) // "$TOC"
        return Partition();
    foreach (i; 0 .. word(table, 8))
    {
        const at = table_header + i * table_entry;
        if (at + table_entry > table.length)
            break;
        const hosts = word(table, at + 12);
        if (hosts != (a | b << 16) && hosts != (b | a << 16))
            continue;
        const offset = word(table, at), size = word(table, at + 4), line = word(table, at + 16);
        if (size < partition_header || offset > region.length || size > region.length - offset)
            break;
        auto memory = region[offset .. offset + size];
        if (word(memory, 0) != 0x5452_5024 || word(memory, 4) != hosts) // "$PRT"
            break;
        return Partition(memory, line ? line : 1);
    }
    return Partition();
}

uint word(const(ubyte)[] memory, size_t at)
    => volatileLoad(cast(uint*)&memory[at]);

void store(ubyte[] memory, size_t at, uint value)
{
    volatileStore(cast(uint*)&memory[at], value);
}


private:

enum uint partition_header = 32, entry_header = 16;
enum uint free_low = 12, free_high = 16;
enum uint table_header = 32, table_entry = 48;
enum uint canary = 0xa5a5;

void barrier()
{
    version (IPQ6010)
        asm nothrow @nogc { "dsb sy" ::: "memory"; }
}


unittest
{
    static align(64) ubyte[0x3000] region;
    region[] = 0;
    auto table = region[0x2000 .. $];
    store(table, 0, 0x434f_5424);
    store(table, 8, 2);
    store(table, 32, 0x800);
    store(table, 36, 0x400);
    store(table, 44, host_global | host_global << 16);
    store(table, 80, 0x1000);
    store(table, 84, 0x400);
    store(table, 92, host_wcss << 16);
    store(table, 96, 32);
    assert(!find_partition(region[], host_apps, host_wcss));
    store(region[], 0x1000, 0x5452_5024);
    store(region[], 0x1004, host_wcss << 16);
    store(region[], 0x100c, 32);
    store(region[], 0x1010, 0x400);

    auto p = find_partition(region[], host_wcss, host_apps);
    assert(p && p.memory.length == 0x400 && p.line == 32);
    assert(!find_partition(region[], host_apps, 7));
    assert(p.find(428) is null);
    auto first = p.allocate(428, 340);
    assert(first.length == 340 && first.ptr is &region[0x1030]);
    assert(p.allocate(478, 32).ptr is &region[0x1030 + 344 + 16]);
    assert(p.find(428) is first && p.allocate(428, 340) is first);
    assert(p.find(478).length == 32);
    assert(p.allocate(479, 0x400) is null);

    // One cached item of 64 bytes, 4 of them padding.
    store(p.memory, 0x3e0, canary | 480 << 16);
    store(p.memory, 0x3e4, 64);
    store(p.memory, 0x3e8, 4);
    store(p.memory, 16, 0x3a0);
    auto cached = p.find(480);
    assert(cached.length == 60 && cached.ptr is &p.memory[0x3a0]);

    store(p.memory, 32, 0);
    assert(p.find(478) is null);
}
