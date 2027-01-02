module urt.driver.mt7621.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

@nogc nothrow:

// tlsf_size() at the default FL_INDEX_MAX (30 on 32-bit) and SL_INDEX_COUNT_LOG2=5.
enum size_t tlsf_control_bytes = 3064;
enum MemFlags c_heap_flags = MemFlags.none;

immutable HeapRegion[1] heap_regions = [HeapRegion(&__heap_start, &__heap_end, "RAM")];
immutable ubyte[8] pool_by_flags;

public import urt.driver.mt7621.cache : cached_alias, is_uncached;
import urt.driver.mt7621.cache : cache_line, dcache_writeback_invalidate, kseg1_bit;

enum dma_granule = cache_line;
void* dma_map(void* ptr, size_t size)
{
    dcache_writeback_invalidate(ptr, size);
    return cast(void*)(cast(size_t)ptr | kseg1_bit);
}

void* dma_unmap(void* ptr, size_t size)
{
    asm nothrow @nogc { "sync" ::: "memory"; }
    return cached_alias(ptr);
}

private extern(C) extern immutable(ubyte) __heap_start, __heap_end;

unittest
{
    import urt.mem.alloc : alloc, default_alignment, free, realloc;

    void[] a = alloc(40, MemFlags.dma);
    assert(is_uncached(a.ptr));
    foreach (i, ref b; cast(ubyte[])a)
        b = cast(ubyte)(i * 7 + 1);

    a = realloc(a, 200, default_alignment, MemFlags.dma);
    assert(is_uncached(a.ptr));
    foreach (i, b; (cast(ubyte[])a)[0 .. 40])
        assert(b == cast(ubyte)(i * 7 + 1));
    free(a);
}
