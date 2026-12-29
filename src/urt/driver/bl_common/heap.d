module urt.driver.bl_common.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

@nogc nothrow:

// tlsf_size() at the default FL_INDEX_MAX (30 on rv32, 32 on the rv64 D0) and SL_INDEX_COUNT_LOG2=5.
enum size_t tlsf_control_bytes = size_t.sizeof == 8 ? 6536 : 3064;
enum MemFlags c_heap_flags = MemFlags.none;

version (BL808_M0)
{
    enum ubyte ocram = 0, psram = 1;

    static immutable HeapRegion[2] heap_regions = [
        HeapRegion(&__ocram_heap_start, &__ocram_heap_end, "SRAM"),
        HeapRegion(&__psram_heap_start, &__psram_heap_end, "PSRAM"),
    ];

    // The E907 has no TCM; OCRAM is its fastest memory, and PSRAM is not DMA-clean.
    static immutable ubyte[8] pool_by_flags = [psram, ocram, psram, ocram, ocram, ocram, ocram, ocram];

    // The CPU copies every page here, to a UART FIFO or a WiFi descriptor, so pages take PSRAM first and OCRAM when it is full.
    enum MemFlags page_flags = MemFlags.none;

    private extern(C) extern immutable(ubyte) __ocram_heap_start, __ocram_heap_end;
    private extern(C) extern immutable(ubyte) __psram_heap_start, __psram_heap_end;
}
else version (BL808)
{
    enum ubyte sram = 0, psram = 1;

    static immutable HeapRegion[2] heap_regions = [
        HeapRegion(&__sram_heap_start, &__sram_heap_end, "SRAM"),
        HeapRegion(&__psram_heap_start, &__psram_heap_end, "PSRAM"),
    ];

    // D0 has no DTCM; SRAM is its fastest memory and DMA reaches it from the D0 bus matrix.
    static immutable ubyte[8] pool_by_flags = [psram, sram, psram, sram, sram, sram, sram, sram];

    private extern(C) extern immutable(ubyte) __sram_heap_start, __sram_heap_end;
    private extern(C) extern immutable(ubyte) __psram_heap_start, __psram_heap_end;
}
else version (BL618)
{
    // General allocations (including fibre stacks) must never fall back
    // to the uncached window. E907 traps unaligned words there.
    immutable HeapRegion[1] heap_regions = [HeapRegion(&__ocram_heap_start, &__ocram_heap_end, "SRAM")];
    immutable ubyte[8] pool_by_flags;
    // Reclaimed memory can be too scattered for the radio library, which asks for up to 3.5 KB at once.
    enum size_t slow_reserve = 32 * 1024;
    private extern(C) extern immutable(ubyte) __ocram_heap_start, __ocram_heap_end;

    /// Reclaiming is unsafe inside an interrupt handler, which always runs with interrupts masked.
    bool c_may_reclaim()
    {
        size_t status;
        asm nothrow @nogc { "csrr %0, mstatus" : "=r" (status); }
        return (status & 0x8) != 0;
    }

    enum dma_granule = 32;
    private enum cache_bit = 1u << 30;

    bool is_uncached(const void* p)
        => cast(size_t)p - (cast(size_t)&__ocram_heap_start & ~cache_bit) <
           &__ocram_heap_end - &__ocram_heap_start;
    void* cached_alias(void* p) => cast(void*)(cast(size_t)p | cache_bit);

    void* dma_map(void* ptr, size_t size)
    {
        // th.dcache.cipa a0 on each complete cache line, as in the BL616 SDK.
        asm nothrow @nogc { "fence rw, rw" ::: "memory"; }
        for (size_t offset = 0; offset < size; offset += dma_granule)
            asm nothrow @nogc { ".word 0x02b5000b" :: "{a0}" (ptr + offset) : "memory"; }
        asm nothrow @nogc { "fence rw, rw" ::: "memory"; }
        return cast(void*)(cast(size_t)ptr & ~cache_bit);
    }

    void* dma_unmap(void* ptr, size_t size)
    {
        asm nothrow @nogc { "fence rw, rw" ::: "memory"; }
        return cached_alias(ptr);
    }
}
