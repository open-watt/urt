module urt.attribute;

version (GNU)
    public import gcc.attributes;
version (LDC)
    public import ldc.attributes;
version (DigitalMars)
{
    enum restrict;
    enum weak;
}

// The public imports above already provide the core compiler attributes:
//   @section("name")   explicit linker section placement
//   @weak              weak linkage
//   @restrict          pointer aliasing hint
//   @optStrategy(...)  optimization strategy override
//   @llvmAttr(...)     arbitrary LLVM function attribute (LDC)
//   @assumeUsed        prevent dead-stripping
//
// Aliases for commonly attributes:

version (LDC)
{
    enum noinline      = llvmAttr("noinline");
    enum always_inline = llvmAttr("alwaysinline");
    enum naked         = llvmAttr("naked");         // no prologue/epilogue
    enum cold          = llvmAttr("cold");          // optimizer: rarely executed (layout hint)
    enum hot           = llvmAttr("hot");           // optimizer: frequently executed (layout hint)
    enum used          = assumeUsed;                // prevent linker dead-stripping
}
else
{
    enum noinline;
    enum always_inline;
    enum naked;
    enum cold;
    enum hot;
    enum used;
}


// --- Execution contracts --------------------------------

// @isr_safe - function upholds the interrupt-context contract: brief,
// non-blocking, takes no lock a non-interrupt path holds without an
// interrupt-safe critical section, and calls only driver functions
// documented critical-safe. Pair with @critical for SRAM residency;
// this marker is the contract, @critical is the placement.
// Registration points that call into interrupt context require it.
enum isr_safe;


// --- Memory placement -----------------------------------

// @critical - code that must execute from internal SRAM.
// Use for ISRs, code that runs during flash erase/write, and paths
// that need deterministic latency (no cache-miss jitter).
// Default (no attribute) = XIP from flash via instruction cache.
//
// Placement alone is not enough: a switch lowered to a jump table puts the table in rodata,
// which lands in flash, so the function faults on dispatch with the cache disabled.
private alias Attrs(A...) = A;
version (LDC) private alias no_tables = Attrs!(llvmAttr("no-jump-tables", "true"));
else          private alias no_tables = Attrs!();

version (Espressif)
{
    // Interrupts can run with the flash cache disabled.
    version (ESP_XIP_SAVE_RESTORE)
        alias critical = Attrs!(section(".iram1"), no_tables, target("no-save-restore"));
    else
        alias critical = Attrs!(section(".iram1"), no_tables);
}
else version (Bouffalo)
{
    // The MCU cannot fetch libgcc register helpers from flash while the SPI controller is busy.
    version (BL808_D0)
        alias critical = Attrs!(section(".ramfunc"), no_tables);
    else
        alias critical = Attrs!(section(".ramfunc"), no_tables, target("no-save-restore"));
}
else version (STM32)    alias critical = Attrs!(section(".ramfunc"), no_tables);
else version (BK7231)   alias critical = Attrs!(section(".ramfunc"), no_tables);
else version (BK7258)   alias critical = Attrs!(section(".ramfunc"), no_tables);
else version (RP2)      alias critical = Attrs!(section(".ramfunc"), no_tables);
else version (CH32)     alias critical = Attrs!(section(".ramfunc"), no_tables);
else                    enum critical;

// RP2040 boots in serial flash mode. A cold cache miss in the UART interrupt
// or its page allocator can cost more than the FIFO's remaining receive time.
version (RP2040) alias irq_hot = critical;
else             enum irq_hot;

// @persist - data that survives a reset (and deep sleep / hibernate where the part has
// retained memory). Not initialized at startup - the whole point is retaining prior values.
version (ESP32_C2)      enum persist = section(".noinit");      // no RTC memory: survives a reset, not deep sleep
else version (Espressif) enum persist = section(".rtc_noinit");
else version (Bouffalo) enum persist = section(".hbn_ram");
else version (RP2)      enum persist = section(".persist");
else version (CH32)     enum persist = section(".persist");
else version (STM32)    enum persist = section(".persist");
else version (Beken)    enum persist = section(".persist");
else version (MT7621)   enum persist = section(".persist");
else version (Qualcomm) enum persist = section(".persist");
else version (BK7258)   enum persist = section(".persist");
else version (AmebaD)   enum persist = section(".persist");
else                    enum persist;

version (Espressif)     enum bool has_persist = true;
else version (Bouffalo) enum bool has_persist = true;
else version (RP2)      enum bool has_persist = true;
else version (CH32)     enum bool has_persist = true;
else version (STM32)    enum bool has_persist = true;
else version (Beken)    enum bool has_persist = true;
else version (MT7621)   enum bool has_persist = true;
else version (Qualcomm) enum bool has_persist = true;
else version (BK7258)   enum bool has_persist = true;
else version (AmebaD)   enum bool has_persist = true;
else                    enum bool has_persist = false;

// @fast_data - data in the fastest available RAM (TCM/DTCM/SRAM).
// Use sparingly: these regions are small and shared with stack/GOT.
// Only for data that starts as zero: most chips clear the region at boot and drop any initial value.
// Only meaningful on platforms with distinct fast/slow data regions.
version (Bouffalo)      enum fast_data = section(".sram_data");
else version (Beken)    enum fast_data = section(".dtcm_data");
else                    enum fast_data;

// @fast_rodata - immutable data eligible for placement in fast memory.
version (BL808_D0)      enum fast_rodata = section(".sram_rodata");
else                    enum fast_rodata;

// @bulk_data - large data in slow, abundant memory (PSRAM / ext RAM).
// Use for big buffers, caches, lookup tables where latency doesn't matter.
version (Espressif)     enum bulk_data = section(".ext_ram.bss");
else version (Bouffalo) enum bulk_data = section(".psram_data");
else                    enum bulk_data;
