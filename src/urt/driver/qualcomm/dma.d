module urt.driver.qualcomm.dma;

version (Qualcomm):

nothrow @nogc:

// Both supported Qualcomm cores use 64-byte lines at the point of coherency.
enum size_t dma_buffer_alignment = 64;

void dma_prepare_tx(const(void)* buffer, size_t length)
    => maintain!(Operation.clean)(buffer, length);

void dma_prepare_rx(const(void)* buffer, size_t length)
    => maintain!(Operation.clean_invalidate)(buffer, length);

void dma_complete_rx(const(void)* buffer, size_t length)
    => maintain!(Operation.invalidate)(buffer, length);

void barrier()
{
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}

private:

enum Operation { clean, clean_invalidate, invalidate }

void maintain(Operation operation)(const(void)* buffer, size_t length)
{
    if (!length)
        return;
    immutable start = cast(size_t)buffer;
    assert((start & (dma_buffer_alignment - 1)) == 0);
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
    for (size_t offset = 0; offset < length; offset += dma_buffer_alignment)
    {
        immutable address = start + offset;
        version (IPQ4018)
        {
            static if (operation == Operation.clean)
                asm nothrow @nogc { "mcr p15, 0, %0, c7, c10, 1" :: "r"(address) : "memory"; }
            else static if (operation == Operation.clean_invalidate)
                asm nothrow @nogc { "mcr p15, 0, %0, c7, c14, 1" :: "r"(address) : "memory"; }
            else
                asm nothrow @nogc { "mcr p15, 0, %0, c7, c6, 1" :: "r"(address) : "memory"; }
        }
        else version (IPQ6010)
        {
            static if (operation == Operation.clean)
                asm nothrow @nogc { "dc cvac, %0" :: "r"(address) : "memory"; }
            else static if (operation == Operation.clean_invalidate)
                asm nothrow @nogc { "dc civac, %0" :: "r"(address) : "memory"; }
            else
                asm nothrow @nogc { "dc ivac, %0" :: "r"(address) : "memory"; }
        }
        else static assert(false, "missing Qualcomm DMA cache backend");
    }
    asm nothrow @nogc { "dsb sy" ::: "memory"; }
}
