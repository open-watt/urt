module urt.driver.qualcomm.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

version (D_LP64) enum size_t tlsf_control_bytes = 6536;
else enum size_t tlsf_control_bytes = 3064;
enum MemFlags c_heap_flags = MemFlags.none;

immutable HeapRegion[1] heap_regions = [HeapRegion(&__heap_start, &__heap_end, "RAM")];
immutable ubyte[8] pool_by_flags;

version (IPQ4018) enum dma_granule = 1 << 20;
else enum dma_granule = 2 << 20;

private extern(C) void dma_set_cacheable(void* base, size_t size, bool cached) nothrow @nogc;

void* dma_map(void* ptr, size_t size) nothrow @nogc
{
    dma_set_cacheable(ptr, size, false);
    return ptr;
}

void* dma_unmap(void* ptr, size_t size) nothrow @nogc
{
    dma_set_cacheable(ptr, size, true);
    return ptr;
}

// Disjoint DDR intervals feed the same ordinary TLSF allocator.
struct RamSpan
{
    immutable(ubyte)* start;
    immutable(ubyte)* end;
}
version (IPQ4018)
    immutable RamSpan[1] extra_ram = [RamSpan(&__low_ram_start, &__low_ram_end)];
else version (IPQ6010)
    immutable RamSpan[3] extra_ram = [
        RamSpan(&__low_ram_start, &__low_ram_end),
        RamSpan(&__image_ram_start, &__image_ram_end),
        RamSpan(&__snapshot_ram_start, &__snapshot_ram_end),
    ];

private:

extern(C) extern immutable(ubyte) __heap_start, __heap_end;
extern(C) extern immutable(ubyte) __low_ram_start, __low_ram_end;
version (IPQ6010)
{
    extern(C) extern immutable(ubyte) __image_ram_start, __image_ram_end;
    extern(C) extern immutable(ubyte) __snapshot_ram_start, __snapshot_ram_end;
}
