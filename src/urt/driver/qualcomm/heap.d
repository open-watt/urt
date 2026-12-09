module urt.driver.qualcomm.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

enum size_t tlsf_control_bytes = 6536;
enum MemFlags c_heap_flags = MemFlags.none;

// EDMA owns dedicated buffers. General allocations do not need a DMA alias.
immutable HeapRegion[1] heap_regions = [HeapRegion(&__heap_start, &__heap_end, "RAM")];
immutable ubyte[8] pool_by_flags = [0, 0, 0, 0, 0, 0, 0, 0];

private:

extern(C) extern immutable(ubyte) __heap_start, __heap_end;
