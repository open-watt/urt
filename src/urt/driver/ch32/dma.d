// CH32V307 general-purpose DMA. Channels number from 0 across both controllers: 0-6 are DMA1's 1-7, 7-17 DMA2's 1-11.
// Each peripheral request is wired to one channel.
module urt.driver.ch32.dma;

import core.volatile;

import urt.driver.ch32 : clock_enable, rcc_ahbpcenr;

@nogc nothrow:

enum uint dma1 = 0, dma2 = 7, num_dma_channels = 18;

enum uint dma_enable     = 1 << 0;
enum uint dma_irq_done   = 1 << 1;
enum uint dma_irq_half   = 1 << 2;
enum uint dma_to_periph  = 1 << 4;
enum uint dma_circular   = 1 << 5;
enum uint dma_mem_step   = 1 << 7;
enum uint dma_urgent     = 3 << 12;

enum uint dma_done = 1 << 1;
enum uint dma_half = 1 << 2;

uint dma_irq(uint channel) pure
    => channel < 7 ? 27 + channel : channel < 12 ? 72 + channel - 7 : 98 + channel - 12;

uint dma_channel(uint irq) pure
    => irq < 34 ? irq - 27 : irq < 77 ? irq - 72 + 7 : irq - 98 + 12;

// Byte transfers between a peripheral register and memory; mode is the dma_* bits above.
void dma_start(uint channel, size_t periph, const(void)* memory, uint length, uint mode)
{
    clock_enable(rcc_ahbpcenr, channel < dma2 ? 0 : 1);
    dma_stop(channel);
    immutable size_t base = channel_base(channel);
    volatileStore(cast(uint*)(base + cntr), length);
    volatileStore(cast(uint*)(base + paddr), cast(uint)periph);
    volatileStore(cast(uint*)(base + maddr), cast(uint)cast(size_t)memory);
    volatileStore(cast(uint*)(base + cfgr), mode | dma_enable);
}

// The registers of one channel, for a caller with no time to look them up.
struct DmaChannel
{
    uint cfgr, cntr, paddr, maddr;
}

DmaChannel* dma_registers(uint channel) pure
    => cast(DmaChannel*)channel_base(channel);

void dma_stop(uint channel)
{
    volatileStore(cast(uint*)(channel_base(channel) + cfgr), 0);
    dma_take_flags(channel);
}

uint dma_remaining(uint channel)
    => volatileLoad(cast(uint*)(channel_base(channel) + cntr)) & 0xFFFF;

// The channel's dma_done and dma_half events since the last take.
uint dma_take_flags(uint channel)
{
    immutable size_t base = channel < 7 ? 0x4002_0000 : channel < 14 ? 0x4002_0400 : 0x4002_04D0;
    immutable uint shift = channel % 7 * 4;
    immutable uint flags = volatileLoad(cast(uint*)base) >> shift & 0xF;
    if (flags)
        volatileStore(cast(uint*)(base + 4), flags << shift);
    return flags & (dma_done | dma_half);
}


private:

enum uint cfgr = 0x0, cntr = 0x4, paddr = 0x8, maddr = 0xC;

// DMA2's channels 8 to 11 sit closer together than the rest, with flag registers of their own.
size_t channel_base(uint channel) pure
{
    if (channel < 7)
        return 0x4002_0008 + channel * 0x14;
    if (channel < 14)
        return 0x4002_0408 + (channel - 7) * 0x14;
    return 0x4002_0490 + (channel - 14) * 0x10;
}
