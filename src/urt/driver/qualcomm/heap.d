module urt.driver.qualcomm.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

version (D_LP64) enum size_t tlsf_control_bytes = 6536;
else enum size_t tlsf_control_bytes = 3064;
enum MemFlags c_heap_flags = MemFlags.none;

// EDMA owns dedicated buffers. General allocations do not need a DMA alias.
immutable HeapRegion[1] heap_regions = [HeapRegion(&__heap_start, &__heap_end, "RAM")];
immutable ubyte[8] pool_by_flags = [0, 0, 0, 0, 0, 0, 0, 0];

private:

extern(C) extern immutable(ubyte) __heap_start, __heap_end;
