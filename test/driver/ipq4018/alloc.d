// A heap below 4 GB, where the radio's 32-bit addresses reach, with a count of what is still allocated.
module urt.driver.posix.alloc;

import urt.mem.alloc : MemFlags;

nothrow @nogc:

enum size_t min_alignment = 8;

enum has_realloc  = false;
enum has_expand   = false;
enum has_memsize  = false;
enum has_exec     = false;
enum has_retain   = false;
enum has_memflags = false;
enum has_pool_usage = false;

__gshared int live;

void[] _alloc(size_t size, size_t alignment, MemFlags) pure
{
    assert(alignment <= header);
    auto block = mmap(null, size + header, 3, 0x62, -1, 0);     // private, anonymous, in the low 2 GB
    if (block is cast(void*)-1)
        return null;
    *cast(size_t*)block = size + header;
    (cast(void function(int) pure nothrow @nogc)&count)(1);
    return block[header .. header + size];
}

void _free(void* ptr) pure
{
    auto block = ptr - header;
    munmap(block, *cast(size_t*)block);
    (cast(void function(int) pure nothrow @nogc)&count)(-1);
}


private:

enum size_t header = 64;

void count(int change)
{
    live += change;
}

extern(C) void* mmap(void* address, size_t length, int protection, int flags, int file, long offset) pure;
extern(C) int munmap(void* address, size_t length) pure;
