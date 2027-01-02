// The vendor's heap calls, on the C library.
module urt.driver.baremetal.heap;

extern(C) nothrow @nogc:

void* malloc(size_t size);
void* calloc(size_t count, size_t size);
void free(void* p);
