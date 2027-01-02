module urt.driver.windows.alloc;

version (Windows):

import urt.mem.alloc : MemFlags;

nothrow @nogc:


enum size_t min_alignment = (void*).sizeof;

enum has_realloc  = false;
enum has_expand   = false;
enum has_memsize  = true;
enum has_exec     = true;
enum has_retain   = false;
enum has_memflags = false;
enum has_pool_usage = false;
enum account_usable_size = true;

void[] _alloc(size_t size, size_t alignment, MemFlags) pure
{
    if (alignment < min_alignment)
        alignment = min_alignment;
    size_t padding = (void*).sizeof + alignment - 1;
    if (size > size_t.max - padding)
        return null;
    void* raw = malloc(size + padding);
    if (!raw)
        return null;
    void* p = cast(void*)((cast(size_t)raw + padding) & ~(alignment - 1));
    raw_block(p) = raw;
    return p[0 .. size];
}

void _free(void* ptr) pure
{
    free(raw_block(ptr));
}

size_t _memsize(void* ptr) pure
{
    void* raw = raw_block(ptr);
    return _msize(raw) - (ptr - raw);
}

void[] _alloc_exec(size_t size) pure
{
    void* p = VirtualAlloc(null, size, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
    return p ? p[0 .. size] : null;
}

void _free_exec(void[] mem) pure
{
    VirtualFree(mem.ptr, 0, MEM_RELEASE);
}


private:

// the block malloc returned is noted just below the aligned address
ref void* raw_block(void* ptr) pure
    => (cast(void**)ptr)[-1];

extern(C) void* malloc(size_t size) pure;
extern(C) void free(void* ptr) pure;
extern(C) size_t _msize(void* ptr) pure;

extern(Windows) void* VirtualAlloc(void* addr, size_t size, uint type, uint protect) pure;
extern(Windows) bool VirtualFree(void* addr, size_t size, uint type) pure;

enum MEM_COMMIT             = 0x1000;
enum MEM_RESERVE            = 0x2000;
enum MEM_RELEASE            = 0x8000;
enum PAGE_EXECUTE_READWRITE = 0x40;

version (unittest)
{
    extern(C) ptrdiff_t _get_heap_handle();
    extern(Windows) size_t HeapSize(ptrdiff_t heap, uint flags, const(void)* mem);
    extern(Windows) int HeapValidate(ptrdiff_t heap, uint flags, const(void)* mem);
}

unittest
{
    import urt.mem.alloc : alloc, expand, free, realloc;

    static size_t heap_size(void[] mem)
    {
        void* raw = raw_block(mem.ptr);
        assert(HeapValidate(_get_heap_handle(), 0, raw), "not a block of the CRT heap");
        return HeapSize(_get_heap_handle(), 0, raw) - (mem.ptr - raw);
    }

    version (Tiny)
    {
        static void check_in_use(size_t)
        {
        }
    }
    else
    {
        import urt.mem.reclaim : memory_in_use;

        size_t baseline = memory_in_use();
        void check_in_use(size_t held)
        {
            assert(memory_in_use() == baseline + held, "the count differs from the heap's size");
        }
    }

    static immutable size_t[6] alignments = [1, 8, 16, 64, 256, 4096];
    foreach (alignment; alignments)
    {
        void[] mem = alloc(100, alignment);
        size_t size = heap_size(mem);
        assert(size >= 100 && _memsize(mem.ptr) == size);
        check_in_use(size);

        mem = realloc(mem, 5000, alignment);
        size = heap_size(mem);
        assert(size >= 5000 && _memsize(mem.ptr) == size);
        check_in_use(size);

        assert(!expand(mem, size + 1), "a block does not grow past its end");
        mem = expand(mem, size);
        assert(mem.length == size);
        (cast(ubyte[])mem)[] = 0xA5;
        mem = expand(mem, 50);
        assert(heap_size(mem) == size && _memsize(mem.ptr) == size);
        check_in_use(size);

        free(mem);
        check_in_use(0);
    }

    assert(_alloc(size_t.max - 8, 64, MemFlags.none) is null, "the padding overflowed the size");
}
