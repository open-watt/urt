// CH32 topology for urt.driver.baremetal.heap: one pool over the RAM the option bytes leave beside the code mirror.
module urt.driver.ch32.heap;

import urt.driver.baremetal.heap : HeapRegion;
import urt.mem.alloc : MemFlags;

@nogc nothrow:

// Matches TLSF_FL_INDEX_MAX=17 with TLSF's default SL_INDEX_COUNT_LOG2=5 and 8-byte alignment.
enum size_t tlsf_control_bytes = 1352;
enum MemFlags c_heap_flags = MemFlags.none;

static immutable HeapRegion[1] heap_regions = [
    HeapRegion(&__heap_start, &__heap_end, "SRAM"),
];

// No data cache, and the DMA controllers reach all of SRAM: dma needs no pool of its own.
static immutable ubyte[8] pool_by_flags = [0, 0, 0, 0, 0, 0, 0, 0];

private extern(C) extern immutable(ubyte) __heap_start, __heap_end;
