module urt.driver.freertos.alloc;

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

void[] _alloc(size_t size, size_t alignment, MemFlags) pure
{
    assert(alignment <= min_alignment, "TODO: allocation aligned beyond the FreeRTOS heap");
    void* p = pvPortMalloc(size);
    return p ? p[0 .. size] : null;
}

void _free(void* ptr) pure
{
    vPortFree(ptr);
}


private:

extern(C) void* pvPortMalloc(size_t size) pure;
extern(C) void vPortFree(void* ptr) pure;
