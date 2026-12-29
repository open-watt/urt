// Each platform's topology supplies heap_regions, pool_by_flags, tlsf_control_bytes and
// c_heap_flags, and optionally page_flags, report_oom, c_may_reclaim and slow_reserve; C's malloc family
// is overridden onto the same pools.
module urt.driver.baremetal.heap;

version (Bouffalo)       { static import urt.driver.bl_common.heap; alias topology = urt.driver.bl_common.heap; }
else version (Beken)     { static import urt.driver.bk7231.heap; alias topology = urt.driver.bk7231.heap; }
else version (STM32)     { static import urt.driver.stm32.heap; alias topology = urt.driver.stm32.heap; }
else version (SingleSRAM) { static import urt.driver.cortex_m.sram; alias topology = urt.driver.cortex_m.sram; }
else version (CH32)      { static import urt.driver.ch32.heap; alias topology = urt.driver.ch32.heap; }
else version (MT7621)    { static import urt.driver.mt7621.heap; alias topology = urt.driver.mt7621.heap; }
else version (Qualcomm)  { static import urt.driver.qualcomm.heap; alias topology = urt.driver.qualcomm.heap; }
else version (BareMetal) static assert(false, "No heap topology for this bare-metal platform");

version (BareMetal):

import urt.attribute : fast_data;
import urt.mem.alloc : MemFlags, default_alignment, mem_speed;
import urt.mem.pressure : MaxUsagePools, note_pool_usage;
import urt.sync.critical : Critical;

enum size_t num_pools = topology.heap_regions.length;
static assert(num_pools <= MaxUsagePools);
private alias tlsf_control_bytes = topology.tlsf_control_bytes;
private alias c_heap_flags = topology.c_heap_flags;
private alias heap_regions = topology.heap_regions;
private alias pool_by_flags = topology.pool_by_flags;
static if (__traits(hasMember, topology, "page_flags"))
    alias page_flags = topology.page_flags;
static assert(MemFlags.max < pool_by_flags.length, "pool_by_flags is indexed by the whole MemFlags");

@nogc nothrow:

private enum dynamic_dma = __traits(hasMember, topology, "dma_granule");
enum size_t min_alignment = 8;

enum has_realloc  = true;
enum has_expand   = false;
enum has_memsize  = true;
enum has_exec     = false;
enum has_retain   = false;
enum has_memflags = true;
enum has_pool_usage = true;
enum account_usable_size = true;

struct HeapRegion
{
    immutable(ubyte)* start;
    immutable(ubyte)* end;
    immutable(char)* name;
}

struct PoolStats
{
    immutable(char)* name;
    size_t total;
    size_t used;
    size_t peak_used;
    size_t largest_free;
}

void[] _alloc(size_t size, size_t alignment, MemFlags flags) pure
{
    alias Fn = void[] function(size_t, size_t, MemFlags) pure nothrow @nogc;
    return (cast(Fn)&alloc_impl)(size, alignment, flags);
}

void[] _realloc(void[] mem, size_t new_size, size_t alignment, MemFlags flags) pure
{
    alias Fn = void[] function(void[], size_t, size_t, MemFlags) pure nothrow @nogc;
    return (cast(Fn)&realloc_impl)(mem, new_size, alignment, flags);
}

void _free(void* ptr) pure
{
    alias Fn = void function(void*) pure nothrow @nogc;
    (cast(Fn)&free_impl)(ptr);
}

size_t _memsize(void* ptr) pure
{
    alias Fn = size_t function(void*) pure nothrow @nogc;
    return (cast(Fn)&memsize_impl)(ptr);
}

void _alloc_failure(size_t size, size_t alignment, MemFlags flags) pure
{
    alias Fn = void function(size_t, size_t, MemFlags) pure nothrow @nogc;
    static if (__traits(hasMember, topology, "report_oom"))
        (cast(Fn)&topology.report_oom)(size, alignment, flags);
    else
        (cast(Fn)&log_oom)(size, alignment, flags);
}

// Walks the pool's blocks: for sysinfo, not hot paths.
void query_pool_stats(size_t idx, out PoolStats stats)
{
    auto guard = _heap_lock.acquire();
    init_pools();
    Pool* p = &_pools[idx];
    stats.name = p.name;
    stats.total = p.size;
    stats.used = p.used;
    stats.peak_used = p.peak_used;
    if (p.tlsf)
        tlsf_walk_pool(p.pool, &walker_max_free, &stats.largest_free);
    static if (__traits(hasMember, topology, "extra_ram"))
    {
        if (idx == 0)
            foreach (i, span; topology.extra_ram)
                if (_extra[i])
                {
                    stats.total += span.end - span.start;
                    tlsf_walk_pool(_extra[i], &walker_max_free, &stats.largest_free);
                }
    }
}

extern(C) void* malloc(size_t size)
{
    return c_realloc(null, size);
}

extern(C) void free(void* ptr)
{
    if (ptr)
        free_impl(ptr);
}

extern(C) void* calloc(size_t count, size_t size)
{
    if (size && count > size_t.max / size)
        return null;
    size_t total = count * size;
    void* p = malloc(total);
    if (p)
        (cast(ubyte*)p)[0 .. total] = 0;
    return p;
}

extern(C) void* realloc(void* ptr, size_t size)
{
    return c_realloc(ptr ? ptr[0 .. memsize_impl(ptr)] : null, size);
}

pragma(mangle, "__malloc_malloc")
extern(C) void* malloc_internal(size_t size) => malloc(size);

pragma(mangle, "__malloc_free")
extern(C) void free_internal(void* ptr) { free(ptr); }


private:

void* c_realloc(void[] mem, size_t size)
{
    void* p = realloc_impl(mem, size, default_alignment, c_heap_flags).ptr;
    static if (__traits(hasMember, topology, "c_may_reclaim"))
    {
        if (!p && size && topology.c_may_reclaim())
        {
            import urt.mem.reclaim : reclaim_memory;

            struct Retry
            {
                void[] mem;
                size_t size;
                void* result;
            }
            auto retry = Retry(mem, size);
            reclaim_memory(size, (void* context) {
                auto r = cast(Retry*)context;
                r.result = realloc_impl(r.mem, r.size, default_alignment, c_heap_flags).ptr;
                return r.result !is null;
            }, &retry);
            p = retry.result;
        }
    }
    return p;
}

alias tlsf_t = void*;
alias pool_t = void*;
alias tlsf_walker = extern(C) void function(void* ptr, size_t size, int used, void* user) nothrow @nogc;

extern(C) tlsf_t tlsf_create(void* mem) pure;
extern(C) pool_t tlsf_add_pool(tlsf_t tlsf, void* mem, size_t bytes) pure;
extern(C) size_t tlsf_size() pure;
extern(C) size_t tlsf_pool_overhead() pure;
extern(C) void*  tlsf_memalign(tlsf_t tlsf, size_t alignment, size_t bytes) pure;
extern(C) void*  tlsf_realloc(tlsf_t tlsf, void* ptr, size_t size) pure;
extern(C) void   tlsf_free(tlsf_t tlsf, void* p) pure;
extern(C) size_t tlsf_block_size(void* p) pure;
extern(C) void   tlsf_walk_pool(pool_t pool, tlsf_walker walker, void* user) pure;

struct Pool
{
    void* base;
    size_t size;
    tlsf_t tlsf;
    pool_t pool;
    size_t used;
    size_t peak_used;
    immutable(char)* name;
}

// Control blocks sit in the fastest RAM whichever bank their pool manages.
@fast_data align(16) __gshared ubyte[tlsf_control_bytes][num_pools] _control;
@fast_data __gshared Pool[num_pools] _pools;
static if (__traits(hasMember, topology, "extra_ram"))
    @fast_data __gshared pool_t[topology.extra_ram.length] _extra;
@fast_data __gshared bool _initialized;

// TLSF has no locking of its own, and C code enters through the malloc overrides from any
// context. Log calls stay outside the lock; they format strings.
@fast_data __gshared Critical _heap_lock;

void[] alloc_impl(size_t size, size_t alignment, MemFlags flags)
{
    void* p;
    bool failed_over;
    {
        auto guard = _heap_lock.acquire();
        init_pools();

        if (!leaves_reserve(size, flags))
            return null;

        static if (dynamic_dma)
            if (flags & MemFlags.dma)
                return alloc_dma(size, alignment);

        size_t primary = pool_by_flags[flags & 7];
        p = allocate(_pools[primary], size, alignment);
        if (!p && !(flags & MemFlags.dma))
        {
            foreach (i, ref pool; _pools)
            {
                if (i == primary)
                    continue;
                p = allocate(pool, size, alignment);
                if (p)
                {
                    failed_over = true;
                    break;
                }
            }
        }
    }

    if (failed_over)
        log_failover(size, alignment, flags);
    return p ? p[0 .. size] : null;
}

void[] realloc_impl(void[] mem, size_t new_size, size_t alignment, MemFlags flags)
{
    import urt.util : is_aligned;

    if (!mem.ptr)
        return alloc_impl(new_size, alignment, flags);
    if (!new_size)
    {
        free_impl(mem.ptr);
        return null;
    }

    {
        auto guard = _heap_lock.acquire();
        if (new_size > mem.length && !leaves_reserve(new_size - mem.length, flags))
            return null;
        bool may_resize = true;
        static if (dynamic_dma)
        {
            if (is_dma(mem.ptr))
            {
                if ((flags & MemFlags.dma) && new_size <= dma_capacity(mem.ptr) && is_aligned(mem.ptr, alignment))
                    return mem.ptr[0 .. new_size];
                may_resize = false;
            }
            else if (flags & MemFlags.dma)
                may_resize = false;
        }
        if (may_resize)
        {
            Pool* owner = pool_of(mem.ptr);
            if (!owner)
                return null;
            size_t old_block = tlsf_block_size(mem.ptr);
            if (!(flags & MemFlags.dma) || owner is &_pools[pool_by_flags[flags & 7]])
            {
                // tlsf_realloc keeps only TLSF's own alignment when it has to move the block.
                if (alignment <= min_alignment)
                {
                    if (void* p = tlsf_realloc(owner.tlsf, mem.ptr, new_size))
                    {
                        owner.used = owner.used - old_block + tlsf_block_size(p);
                        if (owner.used > owner.peak_used)
                            owner.peak_used = owner.used;
                        note_pool_usage(owner - _pools.ptr, owner.used);
                        return p[0 .. new_size];
                    }
                }
                else if (new_size <= old_block && is_aligned(mem.ptr, alignment))
                    return mem.ptr[0 .. new_size];
            }
        }
    }

    void[] moved = alloc_impl(new_size, alignment, flags);
    if (moved.ptr)
    {
        size_t keep = mem.length < new_size ? mem.length : new_size;
        moved[0 .. keep] = mem[0 .. keep];
        free_impl(mem.ptr);
    }
    return moved;
}

void free_impl(void* ptr)
{
    auto guard = _heap_lock.acquire();
    static if (dynamic_dma)
        if (is_dma(ptr))
        {
            free_dma(ptr);
            return;
        }
    Pool* owner = pool_of(ptr);
    if (!owner)
        return;
    owner.used -= tlsf_block_size(ptr);
    note_pool_usage(owner - _pools.ptr, owner.used);
    tlsf_free(owner.tlsf, ptr);
}

size_t memsize_impl(void* ptr)
{
    auto guard = _heap_lock.acquire();
    static if (dynamic_dma)
        if (is_dma(ptr))
            return dma_capacity(ptr);
    return pool_of(ptr) ? tlsf_block_size(ptr) : 0;
}

// Slow memory holds caches. Where it shares a pool with everything else, they stop growing about
// slow_reserve bytes short of full. The limit is approximate: it ignores TLSF's own overhead and
// promises no contiguous block.
bool leaves_reserve(size_t size, MemFlags flags)
{
    static if (__traits(hasMember, topology, "slow_reserve"))
    {
        const unused = _pools[0].size - _pools[0].used;
        return mem_speed(flags) != MemFlags.slow ||
            unused >= topology.slow_reserve && size <= unused - topology.slow_reserve;
    }
    else
        return true;
}

void* allocate(ref Pool pool, size_t size, size_t alignment)
{
    if (!pool.tlsf)
        return null;
    void* p = tlsf_memalign(pool.tlsf, alignment, size);
    if (p)
    {
        pool.used += tlsf_block_size(p);
        if (pool.used > pool.peak_used)
            pool.peak_used = pool.used;
        note_pool_usage(&pool - _pools.ptr, pool.used);
    }
    return p;
}

static if (dynamic_dma)
{
    enum size_t granule = topology.dma_granule;

    // dma_map owns entire cache lines or MMU blocks. TLSF's boundary tags stay
    // accessible to the ordinary heap throughout the ownership transition.
    static if (__traits(hasMember, topology, "cached_alias"))
    {
        alias is_dma = topology.is_uncached;

        size_t dma_capacity(void* ptr)
        {
            return tlsf_block_size(topology.cached_alias(ptr)) & ~(granule - 1);
        }

        void[] alloc_dma(size_t size, size_t alignment)
        {
            if (!size || size > size_t.max - granule)
                return null;
            size_t bytes = (size + granule - 1) & ~(granule - 1);
            void* p = allocate(_pools[0], bytes, alignment < granule ? granule : alignment);
            return p ? topology.dma_map(p, bytes)[0 .. size] : null;
        }

        void free_dma(void* ptr)
        {
            void* raw = topology.dma_unmap(ptr, dma_capacity(ptr));
            release_backing(raw);
        }
    }
    else
    {
        struct DmaSpan
        {
            DmaSpan* next;
            size_t bytes;
            size_t live;
            pool_t pool;
        }
        __gshared DmaSpan* dma_spans;
        align(16) __gshared ubyte[tlsf_control_bytes] dma_control;
        __gshared tlsf_t dma_tlsf;
        extern(C) void tlsf_remove_pool(tlsf_t, pool_t);

        DmaSpan** find_span(void* ptr)
        {
            auto link = &dma_spans;
            while (*link)
            {
                auto span = *link;
                if (ptr >= cast(void*)span && ptr < cast(void*)span + span.bytes)
                    break;
                link = &span.next;
            }
            return link;
        }

        bool is_dma(void* ptr) => *find_span(ptr) !is null;
        size_t dma_capacity(void* ptr) => tlsf_block_size(ptr);

        void[] alloc_dma(size_t size, size_t alignment)
        {
            if (!size || size > size_t.max / 4 || alignment > size_t.max / 4)
                return null;
            if (!dma_tlsf)
                dma_tlsf = tlsf_create(dma_control.ptr);
            if (void* p = tlsf_memalign(dma_tlsf, alignment, size))
            {
                (*find_span(p)).live++;
                return p[0 .. size];
            }

            // Include TLSF alignment slack and its size-class search rounding.
            // tlsf_memalign rounds its internal size plus alignment and header to
            // the requested alignment before it searches its free lists.
            size_t needed = size + 2 * alignment + DmaSpan.sizeof + 128;
            size_t bytes = (needed + needed / 32 + granule - 1) & ~(granule - 1);
            void* raw = allocate(_pools[0], bytes, granule);
            if (!raw)
                return null;
            auto span = cast(DmaSpan*)topology.dma_map(raw, bytes);
            span.bytes = bytes;
            span.pool = tlsf_add_pool(dma_tlsf, span + 1, bytes - DmaSpan.sizeof);
            void* p = span.pool ? tlsf_memalign(dma_tlsf, alignment, size) : null;
            if (!p)
            {
                if (span.pool)
                    tlsf_remove_pool(dma_tlsf, span.pool);
                release_backing(topology.dma_unmap(span, bytes));
                return null;
            }
            span.live = 1;
            span.next = dma_spans;
            dma_spans = span;
            return p[0 .. size];
        }

        void free_dma(void* ptr)
        {
            auto link = find_span(ptr);
            auto span = *link;
            tlsf_free(dma_tlsf, ptr);
            if (--span.live == 0)
            {
                *link = span.next;
                tlsf_remove_pool(dma_tlsf, span.pool);
                release_backing(topology.dma_unmap(span, span.bytes));
            }
        }
    }

    void release_backing(void* raw)
    {
        auto pool = &_pools[0];
        pool.used -= tlsf_block_size(raw);
        tlsf_free(pool.tlsf, raw);
        note_pool_usage(0, pool.used);
    }
}

// A region too small to carry TLSF's pool overhead is left unmanaged.
void init_pools()
{
    if (_initialized)
        return;
    _initialized = true;

    assert(tlsf_size() <= tlsf_control_bytes, "TLSF control block larger than reserved");
    foreach (i, ref p; _pools)
    {
        p.base = cast(void*)heap_regions[i].start;
        p.size = heap_regions[i].end - heap_regions[i].start;
        p.name = heap_regions[i].name;
        if (p.size > tlsf_pool_overhead())
        {
            p.tlsf = tlsf_create(_control[i].ptr);
            p.pool = tlsf_add_pool(p.tlsf, p.base, p.size);
        }
        if (!p.pool)
        {
            p.tlsf = null;
            p.size = 0;
        }
    }
    static if (__traits(hasMember, topology, "extra_ram"))
        foreach (i, span; topology.extra_ram)
            if (_pools[0].tlsf && span.end - span.start > tlsf_pool_overhead())
                _extra[i] = tlsf_add_pool(_pools[0].tlsf, cast(void*)span.start, span.end - span.start);

}

Pool* pool_of(void* ptr)
{
    size_t addr = cast(size_t)ptr;
    foreach (ref p; _pools)
    {
        if (p.tlsf && addr >= cast(size_t)p.base && addr < cast(size_t)p.base + p.size)
            return &p;
    }
    static if (__traits(hasMember, topology, "extra_ram"))
        foreach (i, span; topology.extra_ram)
            if (_extra[i] && addr >= cast(size_t)span.start && addr < cast(size_t)span.end)
                return &_pools[0];
    return null;
}

extern(C) void walker_max_free(void*, size_t size, int used, void* user)
{
    size_t* largest = cast(size_t*)user;
    if (!used && size > *largest)
        *largest = size;
}

void log_oom(size_t size, size_t alignment, MemFlags flags)
{
    __gshared bool reentrant;
    if (reentrant)
        return;
    reentrant = true;
    scope (exit) reentrant = false;

    import urt.log;
    log_error("heap.alloc", "OOM! - size=", size, " align=", alignment, " flags=", cast(int)flags);
}

void log_failover(size_t size, size_t alignment, MemFlags flags)
{
    __gshared bool reentrant;
    if (reentrant)
        return;
    reentrant = true;
    scope (exit) reentrant = false;

    import urt.log;
    log_debug("heap.alloc", "preferred pool full, fell back - size=", size, " align=", alignment, " flags=", cast(int)flags);
}
