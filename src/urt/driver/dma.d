// Ownership handoff for DMA through cached CPU mappings.
module urt.driver.dma;

// Each buffer start and its allocation stride must meet dma_buffer_alignment.
// The caller owns every cache line touched, including the last partial line.
// Hand TX off after the last CPU write. Prepare RX before posting the buffer,
// then complete RX after observing device completion and before CPU access.
// Hardware-owned buffers must not be accessed via any CPU alias.
// MMIO, packed shared descriptors and bus address translation belong to drivers.
version (MT7621)
    public import urt.driver.mt7621.cache : dma_buffer_alignment = cache_line,
        dma_prepare_tx = dcache_writeback_invalidate,
        dma_prepare_rx = dcache_writeback_invalidate,
        dma_complete_rx = dcache_invalidate;
else version (Qualcomm)
    public import urt.driver.qualcomm.dma : dma_buffer_alignment,
        dma_prepare_tx, dma_prepare_rx, dma_complete_rx;
