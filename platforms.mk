# =======================================================================
# URT platform/processor/toolchain configuration
#
# Shared between URT's own Makefile and downstream consumers (OpenWatt etc.).
# Anything that depends on which SoC/core/toolchain we're targeting lives here.
#
# Inputs (set by caller before include):
#   PLATFORM   - SoC/board (esp32-s3, bl808, bl618, bk7231n, rp2350, stm32h7, ...)
#                or OS name (windows, linux, ubuntu, freebsd) for host builds.
#                Auto-detected from `uname` if undefined.
#   PROCESSOR  - CPU core (e907, c906, lx7, cortex-m33, ...). Usually derived
#                from PLATFORM; override only for multi-core SoCs (e.g.
#                bl808 and bl808_d0 for the BL808's two cores).
#   CONFIG     - debug | release | unittest
#   COMPILER   - dmd | ldc | gdc. Auto-promoted to ldc for cross-compile.
#   URT_SRCDIR - path to URT's src/ tree. Default `src` (URT in-tree); outer
#                projects set this to e.g. `third_party/urt/src`.
#   URT_CONFIG_DIR - directory of the urt_config module that tunes uRT. Default
#                uRT's own `config`; a consumer supplies its own to override it.
#   CH32_MEMORY - the CH32V307 code/RAM split its option bytes select (c192_r128, ...).
#   STM32_PART, STM32_HSE_HZ, STM32_DFU_BUTTON
#              - STM32 board facts: memory map (platforms/stm32/stm32_<part>.ld), HSE crystal,
#                and the button that enters the ROM bootloader.
#   CPU_HZ     - the CPU clock, for a part that can only measure it and a board
#                that fixes it (MT7621). Optional; without it the driver measures.
#   URT_NOBUILD_GOALS - the caller's goals that compile nothing (explain, clean, ...).
#                Invoked alone, they skip the toolchain probes and build facts.
#
# Outputs (resolved variables for caller to consume):
#   ARCH, OS, MARCH, MATTR, MABI, PROCESSOR, BUILDNAME, COMPILER, DC
#   DFLAGS               - augmented with triple, mattr, platform version flags
#   URT_SOURCES          - urt/**.d + urt/driver/<platform>/**.d (+ mbedtls.c on host)
#   BAREMETAL_DIR        - dir containing start.S etc. (empty on host targets)
#   BAREMETAL_SRCS       - basenames of asm/c sources for cross-gcc
#   BAREMETAL_GCC        - cross-gcc path
#   BAREMETAL_NM         - cross-nm path
#   BAREMETAL_CFLAGS     - cross-gcc cflags (mcpu/march/mabi/mfpu)
#   RAM_IMAGE_PACKER     - generic raw/deflate RAM-image post-link tool
#   BAREMETAL_LIBC/M/GCC - resolved picolibc/libgcc archive paths
#   ESPRESSIF_PATH, ESPRESSIF_XTENSA_BIN, ESPRESSIF_RISCV32_BIN
#   XTENSA_TWO_STAGE, ESPRESSIF_LLC, XTENSA_MATTR
#
# Caller still owns (NOT set here -- these are app-specific):
#   - BAREMETAL_LD: linker script (app memory map lives in the consumer's
#                   platforms/<x>/ld/*.ld tree). BAREMETAL_LD_DEPS lists what it INCLUDEs.
#   - `-J` string-imports for app config dirs (consumer's platforms/<x>/).
#   - Vendor SDK roots and blob paths (BK_SDK_ROOT, ESP_PROJECT_DIR, ...).
#   - Final link/objcopy/packaging (containers, .bin, flashing, OTA).
#   - The build rule that actually produces $(TARGET).
# =======================================================================

URT_SRCDIR ?= src
BK7231_PLATFORMS := bk7231n bk7231t bk7238

# URT checkout root (./ in-tree, <consumer>/third_party/urt/ downstream).
# Used to locate vendor.mk and the vendored blob trees.
URT_ROOT := $(dir $(URT_SRCDIR))
RAM_IMAGE_PACKER := $(URT_ROOT)tools/pack_ram_image.py
CONFIG     ?= debug
COMPILER   ?= dmd

# Toolchain probes and build facts are spawned only for a goal that compiles.
URT_NOBUILD_GOALS += clean clean-all
URT_BUILDING := $(if $(MAKECMDGOALS),$(filter-out $(URT_NOBUILD_GOALS),$(MAKECMDGOALS)),build)

# Windows always sets env OS=Windows_NT -- normalize so OS-conditional blocks
# (driver/windows source selection, host triple) recognize it. Plain `:=` (not
# `override`) so platform blocks can still set OS=baremetal/freertos for cross.
ifeq ($(OS),Windows_NT)
    OS := windows
endif

# =======================================================================
# PLATFORM -- SoC/board identity
#
# Sets: BUILDNAME, PROCESSOR (default), OS, vendor version flags,
#       platform source paths, vendor-specific GCC wrappers (Xtensa).
# =======================================================================

ifeq ($(PLATFORM),esp8266)
    # ESP8266 has no FPU!
    BUILDNAME := esp8266
    PROCESSOR := l106
    OS = freertos
    XTENSA_GCC := xtensa-lx106-elf-gcc
else ifeq ($(PLATFORM),esp32)
    BUILDNAME := esp32
    PROCESSOR := lx6
    OS = freertos
    XTENSA_GCC := xtensa-esp32-elf-gcc
else ifeq ($(PLATFORM),esp32-s2)
    # Single-core LX7, 240MHz -- NO FPU, NO loops
    BUILDNAME := esp32-s2
    PROCESSOR := lx7
    OS = freertos
    XTENSA_GCC := xtensa-esp32s2-elf-gcc
else ifeq ($(PLATFORM),esp32-s3)
    # Dual-core LX7, 240MHz -- FPU, loops, hardware unaligned access
    BUILDNAME := esp32-s3
    PROCESSOR := lx7
    OS = freertos
    XTENSA_GCC := xtensa-esp32s3-elf-gcc
    MATTR = +fp,+loop
    # S3 has S32C1I (the S2 does not); see lx6 for why llc needs both of these.
    XTENSA_LLC_EXTRA_MATTR := +s32c1i
    XTENSA_LLC_EXTRA_FLAGS := --disable-tail-duplicate
    DFLAGS := $(DFLAGS) -d-version=SupportUnaligned
else ifeq ($(PLATFORM),esp32-s31)
    # Dual-core RV32IMAFC, 300MHz -- FPU, atomics
    BUILDNAME := esp32-s31
    PROCESSOR := e907
    OS = freertos
else ifeq ($(PLATFORM),esp32-h2)
    # RV32IMAC, 96MHz -- has atomics
    BUILDNAME := esp32-h2
    PROCESSOR := esp32c6
    OS = freertos
else ifeq ($(PLATFORM),esp32-c2)
    BUILDNAME := esp32-c2
    PROCESSOR := e906
    OS = freertos
else ifeq ($(PLATFORM),esp32-c3)
    BUILDNAME := esp32-c3
    PROCESSOR := e906
    OS = freertos
else ifeq ($(PLATFORM),esp32-c5)
    # RV32IMAC, 240MHz -- has atomics
    BUILDNAME := esp32-c5
    PROCESSOR := esp32c6
    OS = freertos
else ifeq ($(PLATFORM),esp32-c6)
    # RV32IMAC, 160MHz -- has atomics
    BUILDNAME := esp32-c6
    PROCESSOR := esp32c6
    OS = freertos
else ifeq ($(PLATFORM),esp32-p4)
    # HP core: RV32IMAFC with Espressif PIE extensions, 360MHz.
    BUILDNAME := esp32-p4
    PROCESSOR := esp32p4
    OS = freertos
else ifeq ($(PLATFORM),esp32-p4x)
    # The P4 from revision v3.0, sold as the P4X: a different register map and different
    # ISA extensions, but the same rv32imafc/ilp32f base the D side compiles for.
    BUILDNAME := esp32-p4x
    PROCESSOR := esp32p4
    OS = freertos
else ifeq ($(PLATFORM),bl808)
    # BL808 M0, the T-Head E907 RV32IMAFC that owns the chip; D0 is an optional expansion core
    BUILDNAME := bl808
    PROCESSOR := e907
    OS = baremetal
else ifeq ($(PLATFORM),bl808_d0)
    # BL808 D0, the T-Head C906 RV64GC multimedia core, started by M0
    BUILDNAME := bl808_d0
    PROCESSOR := c906
    OS = baremetal
else ifeq ($(PLATFORM),bl618)
    # Sipeed M0P -- Bouffalo BL618, single-core T-Head E907 RV32IMAFC, 320MHz
    BUILDNAME := bl618
    PROCESSOR := e907
    OS = baremetal
else ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
    # Beken ARM968E-S family (ARMv5TE)
    BUILDNAME := $(PLATFORM)
    PROCESSOR := arm968e-s
    # ARMv5TE silently rounds unaligned halfword stores down.
    STRICT_ALIGN := 1
    TLSF_DEFINES := -DTLSF_SL_INDEX_COUNT_LOG2=4 -DTLSF_FL_INDEX_MAX=18
    OS = baremetal
    RAM_IMAGE ?= raw
else ifeq ($(PLATFORM),rtl8720)
    BUILDNAME := rtl8720
    PROCESSOR := cortex-m33
    STRICT_ALIGN := 0
    OS = baremetal
else ifeq ($(PLATFORM),bk7258)
    # Beken BK7258 -- three Cortex-M33 cores (CPU0 runs uRT), 240MHz, 640KB SRAM, 8MB XIP flash, Wi-Fi 6, BLE 5.4
    BUILDNAME := bk7258
    PROCESSOR := cortex-m33
    STRICT_ALIGN := 0
    OS = baremetal
else ifeq ($(PLATFORM),bk7239n)
    # Beken BK7239N -- STAR-MC1 (a Cortex-M33 without an FPU), 240MHz, 512KB SRAM, XIP flash, dual-band Wi-Fi 6, BLE 6.0, 802.15.4
    BUILDNAME := bk7239n
    PROCESSOR := cortex-m33
    MABI := soft
    STRICT_ALIGN := 0
    OS = baremetal
else ifeq ($(PLATFORM),rp2040)
    BUILDNAME := rp2040
    PROCESSOR := cortex-m0plus
    OS = baremetal
else ifeq ($(PLATFORM),rp2350)
    # Raspberry Pi RP2350 -- dual Cortex-M33, 150MHz, 520KB SRAM, XIP QSPI flash
    BUILDNAME := rp2350
    PROCESSOR := cortex-m33
    STRICT_ALIGN := 0
    OS = baremetal
else ifeq ($(PLATFORM),ch32v307)
    # WCH CH32V307 -- QingKe V4F RV32IMAFC; the low end of flash runs from an SRAM mirror.
    BUILDNAME := ch32v307
    PROCESSOR := qingke-v4f
    OS = baremetal
    CH32_MEMORY ?= c192_r128
else ifeq ($(PLATFORM),stm32h7)
    BUILDNAME := stm32h7
    PROCESSOR := cortex-m7
    STRICT_ALIGN := 0
    OS = baremetal
    STM32_VARIANT = h7
    STM32_PART ?= h743vi
    MFPU = fpv5-d16
else ifeq ($(PLATFORM),stm32f7)
    BUILDNAME := stm32f7
    PROCESSOR := cortex-m7
    STRICT_ALIGN := 0
    OS = baremetal
    STM32_VARIANT = f7
    STM32_PART ?= f746ng
    MFPU = fpv5-d16
else ifeq ($(PLATFORM),stm32f4)
    BUILDNAME := stm32f4
    PROCESSOR := cortex-m4
    STRICT_ALIGN := 0
    OS = baremetal
    STM32_VARIANT = f4
    STM32_PART ?= f407vg
    MFPU = fpv4-sp-d16
else ifeq ($(PLATFORM),mt7621)
    # MediaTek MT7621A -- dual MIPS 1004Kc (2 VPEs each), 880MHz, no FPU. RAM-resident ELF
    # loaded by the board's bootloader (RouterBOOT netboot or flash).
    BUILDNAME := mt7621
    PROCESSOR := 1004kc
    OS = baremetal
else ifeq ($(PLATFORM),ipq4018)
    BUILDNAME := ipq4018
    PROCESSOR := cortex-a7
    OS := baremetal
    # The startup never enables CP10 or CP11.
    MABI := soft
    MATTR := -neon,-vfp2,-vfp3,-vfp4
    # The runtime runs with the MMU off, where DDR is Strongly-ordered and faults unaligned accesses.
    STRICT_ALIGN := 1
else ifeq ($(PLATFORM),ipq6010)
    BUILDNAME := ipq6010
    PROCESSOR := cortex-a53
    OS := baremetal
else ifeq ($(PLATFORM),routeros)
    # MikroTik RouterOS container (ARM64 Linux). Packaging is consumer-side.
    BUILDNAME := routeros
    PROCESSOR := aarch64-generic
    OS := linux
else
  ifeq ($(origin PLATFORM),undefined)
    # No platform specified -- auto-detect host. Windows names its machine in the environment of
    # every process, MSYS and Cygwin included; a 32-bit make reads the native one from W6432.
    ifdef PROCESSOR_ARCHITECTURE
        OS := windows
        UNAME_M := $(or $(PROCESSOR_ARCHITEW6432),$(PROCESSOR_ARCHITECTURE))
    else
        OS ?= linux
        ifndef ARCH
            UNAME_M := $(shell uname -m)
        endif
    endif

    PLATFORM := $(OS)

    ifndef ARCH
        ifeq ($(UNAME_M),x86_64)
            ARCH := x86_64
        else ifeq ($(UNAME_M),amd64)
            ARCH := x86_64
        else ifeq ($(UNAME_M),AMD64)
            ARCH := x86_64
        else ifeq ($(UNAME_M),i686)
            ARCH := x86
        else ifeq ($(UNAME_M),i386)
            ARCH := x86
        else ifeq ($(UNAME_M),x86)
            ARCH := x86
        else ifeq ($(UNAME_M),ARM64)
            ARCH := arm64
        else ifeq ($(UNAME_M),aarch64)
            ARCH := arm64
        else ifeq ($(UNAME_M),arm64)
            ARCH := arm64
        else ifeq ($(UNAME_M),armv7l)
            ARCH := arm
        else ifeq ($(UNAME_M),riscv64)
            ARCH := riscv64
        endif
    endif
  endif
endif

# Bare-processor fallback: if PLATFORM was set but didn't match any known
# platform above, treat it as a raw processor name (e.g., make PLATFORM=e906).
ifndef PROCESSOR
  ifdef PLATFORM
    ifneq ($(PLATFORM),$(OS))
      PROCESSOR := $(PLATFORM)
    endif
  endif
endif

# =======================================================================
# PROCESSOR -- CPU core identity
#
# Sets: ARCH, MARCH, MABI. Pure ISA/compiler-target config.
# OS is set with ?= only as a fallback for bare-processor builds;
# PLATFORM always takes precedence.
# =======================================================================

ifdef PROCESSOR
  ifeq ($(PROCESSOR),aarch64-generic)
      ARCH = arm64
  else ifeq ($(PROCESSOR),cortex-a53)
      ARCH = arm64
      MARCH = cortex-a53
  else ifeq ($(PROCESSOR),cortex-a7)
      ARCH = arm
      MARCH = cortex-a7
  else ifeq ($(PROCESSOR),cortex-m4)
      ARCH = thumb
      MARCH = cortex-m4
  else ifeq ($(PROCESSOR),arm968e-s)
      ARCH = arm
      MARCH = arm968e-s
      MABI = soft
      OS ?= baremetal
  else ifeq ($(PROCESSOR),cortex-m0plus)
      ARCH = thumb
      MARCH = cortex-m0plus
      MABI = soft
      STRICT_ALIGN := 1
      OS ?= baremetal
  else ifeq ($(PROCESSOR),cortex-m33)
      ARCH = thumb
      MARCH = cortex-m33
  else ifeq ($(PROCESSOR),cortex-m7)
      ARCH = thumb
      MARCH = cortex-m7
  else ifeq ($(PROCESSOR),l106)
      ARCH  = xtensa
  else ifeq ($(PROCESSOR),lx6)
      ARCH  = xtensa
      # +miscsr unlocks the MISC0-3 scratch registers the synthesized reflex NMI handler saves into;
      # it must ride the per-function target-features LDC emits, which override llc's -mattr.
      MATTR = +fp,+loop,+mac16,+dfpaccel,+miscsr
      # ESP32 IDF libc omits 1/2/4-byte __atomic helpers because LX6 has S32C1I; Espressif llc knows this feature but upstream LDC does not.
      XTENSA_LLC_EXTRA_MATTR := +s32c1i
      # Espressif LLVM 20 crashes while releasing its assumption cache when tail duplication and S32C1I atomic lowering are both enabled.
      XTENSA_LLC_EXTRA_FLAGS := --disable-tail-duplicate
  else ifeq ($(PROCESSOR),lx7)
      ARCH  = xtensa
  else ifeq ($(PROCESSOR),k210)
      ARCH  = riscv64
      MARCH = rv64imafdc
      MATTR = +m,+a,+f,+d,+c,+zicsr,+zifencei
      MABI  = lp64d
      OS ?= baremetal
  else ifeq ($(PROCESSOR),c906)
      ARCH  = riscv64
      MARCH = rv64imafdc
      MATTR = +m,+a,+f,+d,+c,+unaligned-scalar-mem,+xtheadba,+xtheadbb,+xtheadbs,+xtheadcmo,+xtheadcondmov,+xtheadfmemidx,+xtheadmac,+xtheadmemidx,+xtheadsync
      MABI  = lp64d
      OS ?= baremetal
  else ifeq ($(PROCESSOR),e902)
      ARCH  = riscv
      MARCH = rv32emc
      MATTR = +e,+m,+c
      MABI  = ilp32e
      OS ?= baremetal
  else ifeq ($(PROCESSOR),e906)
      ARCH  = riscv
      MARCH = rv32imc
      MATTR = +m,+c
      MABI  = ilp32
      OS ?= freertos
  else ifeq ($(PROCESSOR),e907)
      ARCH  = riscv
      MARCH = rv32imafc
      MATTR = +m,+a,+f,+c
      MABI  = ilp32f
      OS ?= freertos
  else ifeq ($(PROCESSOR),qingke-v4f)
      ARCH  = riscv
      MARCH = rv32imafc
      MATTR = +m,+a,+f,+c
      MABI  = ilp32f
      OS ?= baremetal
  else ifeq ($(PROCESSOR),esp32c6)
      # RV32IMAC with no FPU (ESP32-C5 and C6); IDF links these soft-float.
      ARCH  = riscv
      MARCH = rv32imac
      MATTR = +m,+a,+c
      MABI  = ilp32
      OS ?= freertos
  else ifeq ($(PROCESSOR),esp32p4)
      ARCH  = riscv
      MARCH = rv32imafc
      MATTR = +m,+a,+f,+c
      MABI  = ilp32f
      OS ?= freertos
  else ifeq ($(PROCESSOR),1004kc)
      ARCH  = mipsel
      MARCH = mips32r2
      OS ?= baremetal
  endif
endif

ifneq ($(filter bl808 bl808_d0 bl618,$(PLATFORM))$(filter qingke-v4f,$(PROCESSOR)),)
    MATTR := $(MATTR),+relax,+save-restore
else ifneq ($(filter esp32-c5 esp32-c6 esp32-p4,$(PLATFORM)),)
    ifeq ($(ESP_IDF_LLD),1)
        MATTR := $(MATTR),+relax
        ifneq ($(filter esp32-c5 esp32-c6,$(PLATFORM)),)
            ifeq ($(ESP_XIP_SAVE_RESTORE),1)
                MATTR := $(MATTR),+save-restore
                DFLAGS := $(DFLAGS) -d-version=ESP_XIP_SAVE_RESTORE
            endif
        endif
    endif
endif

ifndef BUILDNAME
    ifdef PROCESSOR
        BUILDNAME := $(PROCESSOR)
    else
        BUILDNAME := $(ARCH)_$(OS)
    endif
endif

# =======================================================================
# Compiler auto-selection: cross-compilation targets use LDC
# =======================================================================

ifeq ($(COMPILER),dmd)
ifdef ARCH
ifneq ($(ARCH),x86_64)
ifneq ($(ARCH),x86)
    COMPILER = ldc
endif
endif
endif
endif

ifeq ($(COMPILER),dmd)
    VERSION_FLAG := -version=
else ifeq ($(COMPILER),gdc)
    VERSION_FLAG := -fversion=
else
    VERSION_FLAG := -d-version=
endif

# =======================================================================
# Toolchain discovery (Espressif)
# =======================================================================

ESPRESSIF_PATH ?= $(wildcard $(HOME)/.espressif)
ifdef ESPRESSIF_PATH
    ESPRESSIF_XTENSA_BIN := $(lastword $(sort $(wildcard $(ESPRESSIF_PATH)/tools/xtensa-esp-elf/*/xtensa-esp-elf/bin)))
    ESPRESSIF_RISCV32_BIN := $(lastword $(sort $(wildcard $(ESPRESSIF_PATH)/tools/riscv32-esp-elf/*/riscv32-esp-elf/bin)))
endif

# =======================================================================
# Toolchain discovery (MIPS): no distro ships a bare-metal soft-float mipsel toolchain.
# The musl.cc muslsf gcc assembles and preprocesses; its libgcc is PIC abicalls code that
# derives gp from t9, so MIPSEL_SYSROOT carries picolibc and compiler-rt builtins built
# non-PIC. Recipe: platforms/mt7621/README.txt.
# =======================================================================

MIPSEL_GCC ?= $(or $(shell which mipsel-linux-muslsf-gcc 2>/dev/null),$(wildcard $(HOME)/toolchains/mipsel-linux-muslsf-cross/bin/mipsel-linux-muslsf-gcc),mipsel-linux-muslsf-gcc)
MIPSEL_SYSROOT ?= $(HOME)/toolchains/picolibc-mipsel

# =======================================================================
# URT_SOURCES -- urt/**.d + urt/driver/<platform>/**.d
#
# Caller appends app sources separately. C glue (mbedtls) is host-only.
# =======================================================================

# The D files below each directory. Windows spawns slowly and globs fast; WSL's 9p mounts are the reverse.
ifdef PROCESSOR_ARCHITECTURE
    urt_find_d = $(wildcard $(addsuffix /*.d,$(1))) $(foreach d,$(patsubst %/,%,$(wildcard $(addsuffix /*/,$(1)))),$(call urt_find_d,$(d)))
else
    urt_find_d = $(shell find $(foreach d,$(1),"$(d)") -type f -name '*.d')
endif

ifneq ($(URT_BUILDING),)
    URT_D_FILES := $(call urt_find_d,$(URT_SRCDIR))
endif
urt_d_files = $(foreach d,$(1),$(filter $(d)/%,$(URT_D_FILES)))

URT_SOURCES := $(filter-out $(URT_SRCDIR)/urt/driver/%,$(URT_D_FILES))
URT_SOURCES := $(URT_SOURCES) $(strip $(foreach f,$(call urt_d_files,$(URT_SRCDIR)/urt/driver),$(if $(findstring /,$(f:$(URT_SRCDIR)/urt/driver/%=%)),,$(f))))
URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/baremetal)

URT_CONFIG_DIR ?= $(URT_ROOT)config
URT_SOURCES := $(URT_SOURCES) $(URT_CONFIG_DIR)/urt_config.d
DFLAGS := $(DFLAGS) -I$(URT_CONFIG_DIR)

# mbedtls availability -- host posix builds get it from system libs,
# ESP-IDF ships it for esp% targets (linked via IDF main component).
# User can force via USE_MBEDTLS=1/0 on the command line.
ifneq ($(filter linux ubuntu freebsd,$(OS)),)
    USE_MBEDTLS ?= 1
endif
ifneq ($(filter esp%,$(PLATFORM)),)
    USE_MBEDTLS ?= 1
endif
ifneq ($(filter bl808 bl808_d0 bl618,$(PLATFORM)),)
    USE_MBEDTLS ?= 1
endif

# mbedtls C glue: host posix builds compile it directly via URT_SOURCES.
# Embedded targets must compile it via their platform's build system
# (e.g. esp32 via IDF main component, bouffalo via consumer Makefile) so
# the cross-compiler picks up the right mbedtls headers.
ifeq ($(USE_MBEDTLS),1)
ifeq ($(filter freertos baremetal,$(OS)),)
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/internal/mbedtls.c
endif
endif

ifneq ($(filter bl808 bl808_d0,$(PLATFORM)),)
  URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl_common $(URT_SRCDIR)/urt/driver/bl808)
endif
ifeq ($(PLATFORM),bl808)
    # M0 is an E907 with the BL618's peripheral drivers.
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl618)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl808_m0)
endif
ifeq ($(PLATFORM),bl808_d0)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl808_d0)
endif
ifeq ($(PLATFORM),bl618)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl618)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bl_common)
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/bl808/watchdog.d
endif
ifneq ($(filter cortex-m%,$(PROCESSOR)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/cortex_m)
    ifeq ($(CORTEX_M_PREEMPTIBLE_WORKER),1)
        ifneq ($(OS),baremetal)
            $(error CORTEX_M_PREEMPTIBLE_WORKER requires bare metal)
        endif
        DFLAGS := $(DFLAGS) -d-version=CortexMPreemptibleWorker
    endif
endif
ifneq ($(filter arm thumb,$(ARCH)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/arm)
endif
ifeq ($(ARCH),arm64)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/aarch64)
endif
ifneq ($(filter x86 x86_64,$(ARCH)),)
  ifneq ($(OS),windows)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/x86)
  endif
endif
ifneq ($(filter riscv riscv64,$(ARCH)),)
  ifeq ($(OS),baremetal)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/riscv)
  else ifneq ($(OS),freertos)
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/riscv/fibre.d
  endif
endif
ifeq ($(ARCH),mipsel)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/mips)
endif
ifeq ($(ARCH),xtensa)
  ifneq ($(OS),freertos)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/xtensa)
  endif
endif
ifeq ($(PLATFORM),rtl8720)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/ameba)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
else ifeq ($(CONFIG)$(filter windows linux ubuntu freebsd,$(OS)),unittest$(OS))
    # Hosted tests exercise the AmebaD paths without hardware.
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/identity.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_station.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/trng.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_glue.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_packets.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/reset.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wifi.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_ap.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_power.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_control.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_model.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ameba/wlan_sta.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq4018/firmware.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq4018/link.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/commands.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/frames.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/glink.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/htc.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/htt.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/image.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/qrtr.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/smem.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/wlfw.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/ipq6010/wmi.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/qualcomm/peer.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/qualcomm/scan.d
endif
ifneq ($(filter bk7239n bk7258,$(PLATFORM)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bk7258)
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/bk7231/pbuf.d
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/bk7231/ota.d
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
endif
ifeq ($(PLATFORM),rp2040)
    URT_SOURCES := $(URT_SOURCES) $(addprefix $(URT_SRCDIR)/urt/driver/rp2/,package.d uart.d irq.d timer.d gpio.d reset.d watchdog.d flash.d bootrom.d identity.d event.d pwm.d ws2812.d)
else ifeq ($(PLATFORM),rp2350)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/rp2)
endif
ifeq ($(PLATFORM),ch32v307)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/ch32)
    # Peripheral IP the CH32 shares with the STM32 line.
    URT_SOURCES := $(URT_SOURCES) $(URT_SRCDIR)/urt/driver/stm32/trng.d $(URT_SRCDIR)/urt/driver/stm32/uart.d
endif
ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/bk7231)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
endif
ifneq ($(filter esp%,$(PLATFORM)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/esp32)
endif
ifdef STM32_VARIANT
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/stm32)
endif
ifeq ($(PLATFORM),mt7621)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/mt7621)
endif
ifeq ($(PLATFORM),ipq4018)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/ipq4018 $(URT_SRCDIR)/urt/driver/qualcomm $(URT_SRCDIR)/urt/driver/wpa)
endif
ifeq ($(PLATFORM),ipq6010)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/ipq6010 $(URT_SRCDIR)/urt/driver/qualcomm $(URT_SRCDIR)/urt/driver/wpa)
endif
ifeq ($(OS),windows)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/windows)
  ifeq ($(CONFIG),unittest)
    # Linux builds always have these.
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
  endif
endif
ifneq ($(filter linux ubuntu freebsd,$(OS)),)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/posix)
    # Native WPA STA supplicant + 4-way handshake (and its EAPOL/802.1X codec),
    # driven by the nl80211 backend in src/driver/linux instead of wpa_supplicant.
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/wpa)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/dot1x)
endif
ifeq ($(OS),freertos)
    URT_SOURCES := $(URT_SOURCES) $(call urt_d_files,$(URT_SRCDIR)/urt/driver/freertos)
endif

# =======================================================================
# DFLAGS -- version flags + previews
#
# Only platform/processor *version* flags live here (so URT's urt/driver/<x> code
# can `version (BL808)` etc.). Consumer-side `-J platforms/<x>` string
# imports stay in the consumer Makefile.
# =======================================================================

DFLAGS := $(DFLAGS) -preview=bitfields -preview=rvaluerefparam -preview=in #-preview=nosharedaccess <- TODO

# OS-level versions
ifeq ($(OS),freertos)
    DFLAGS := $(DFLAGS) -d-version=FreeRTOS
endif
ifeq ($(OS),baremetal)
    DFLAGS := $(DFLAGS) -d-version=BareMetal
endif
ifneq ($(filter freertos baremetal,$(OS)),)
    DFLAGS := $(DFLAGS) -d-version=Embedded
endif

# "Tiny" targets: <~350KB RAM and <2MB flash, or no external memory at all.
# Code gates nice-to-haves (verbose help, optional protocols) behind
# `version (Tiny)` to minimise binary size. Override with TINY=1/0.
ifneq ($(filter esp8266 $(BK7231_PLATFORMS) esp32-c2 esp32-h2 esp32-s2 ch32v307,$(PLATFORM)),)
    TINY ?= 1
endif
ifeq ($(TINY),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)Tiny
endif
ifeq ($(USE_MBEDTLS),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)MbedTLS
endif

# Vendor/family versions consumed by URT's urt/driver/<x> code
ifneq ($(filter esp%,$(PLATFORM)),)
    DFLAGS := $(DFLAGS) -d-version=Espressif -d-version=CRuntime_Picolibc
    USE_LWIP := 1
endif
ifeq ($(PLATFORM),bl808)
    DFLAGS := $(DFLAGS) -d-version=BL808 -d-version=BL808_M0 -d-version=Bouffalo -d-version=CRuntime_Picolibc
endif
ifeq ($(PLATFORM),bl808_d0)
    DFLAGS := $(DFLAGS) -d-version=BL808 -d-version=BL808_D0 -d-version=Bouffalo -d-version=CRuntime_Picolibc
endif
ifeq ($(PLATFORM),bl618)
    DFLAGS := $(DFLAGS) -d-version=BL618 -d-version=Bouffalo -d-version=CRuntime_Picolibc
endif
ifneq ($(filter bk7239n bk7258 rtl8720 rp2040 rp2350,$(PLATFORM)),)
    DFLAGS := $(DFLAGS) -d-version=SingleSRAM -d-version=CRuntime_Picolibc
    TLSF_DEFINES := -DTLSF_FL_INDEX_MAX=20
endif
ifeq ($(PLATFORM),rtl8720)
    DFLAGS := $(DFLAGS) -d-version=Realtek -d-version=AmebaD
endif
ifeq ($(PLATFORM),bk7258)
    DFLAGS := $(DFLAGS) -d-version=BK7258
endif
ifeq ($(PLATFORM),bk7239n)
    DFLAGS := $(DFLAGS) -d-version=BK7258 -d-version=BK7239N
endif
ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
    DFLAGS := $(DFLAGS) -d-version=RP2
endif
ifeq ($(PLATFORM),rp2040)
    DFLAGS := $(DFLAGS) -d-version=RP2040 -L--defsym=__rp2040=1
else ifeq ($(PLATFORM),rp2350)
    DFLAGS := $(DFLAGS) -d-version=RP2350
endif
ifeq ($(PLATFORM),mt7621)
    DFLAGS := $(DFLAGS) -d-version=MT7621 -d-version=CRuntime_Picolibc
endif
ifeq ($(PLATFORM),ipq4018)
    DFLAGS := $(DFLAGS) -d-version=IPQ4018 -d-version=Qualcomm -d-version=CRuntime_Picolibc
endif
ifeq ($(PLATFORM),ipq6010)
    DFLAGS := $(DFLAGS) -d-version=IPQ6010 -d-version=Qualcomm
endif
ifeq ($(PLATFORM),ch32v307)
    DFLAGS := $(DFLAGS) -d-version=CH32 -d-version=CH32V307 -d-version=CRuntime_Picolibc
    # SRAM tops out at 128 KB; urt.driver.ch32.heap sizes the TLSF control block to match.
    TLSF_DEFINES := -DTLSF_FL_INDEX_MAX=17
    CH32_LD_DIR := $(URT_ROOT)platforms/ch32
    CH32_LD := $(CH32_LD_DIR)/ch32v307_$(CH32_MEMORY).ld
    BAREMETAL_LD_DEPS := $(CH32_LD) $(CH32_LD_DIR)/ch32v307.ld
    DFLAGS := $(DFLAGS) -L-L$(CH32_LD_DIR)
endif
ifdef STM32_VARIANT
    DFLAGS := $(DFLAGS) -d-version=STM32 -d-version=CRuntime_Picolibc
    # No STM32 pool reaches 1 MB; urt.driver.stm32.heap sizes the TLSF control blocks to match.
    TLSF_DEFINES := -DTLSF_FL_INDEX_MAX=20
    ifeq ($(STM32_VARIANT),f4)
        DFLAGS := $(DFLAGS) -d-version=STM32F4
    else ifeq ($(STM32_VARIANT),f7)
        DFLAGS := $(DFLAGS) -d-version=STM32F7
    else ifeq ($(STM32_VARIANT),h7)
        DFLAGS := $(DFLAGS) -d-version=STM32H7
    endif
    STM32_LD_DIR := $(URT_ROOT)platforms/stm32
    STM32_LD := $(STM32_LD_DIR)/stm32_$(STM32_PART).ld
    BAREMETAL_LD_DEPS := $(STM32_LD) $(STM32_LD_DIR)/stm32_common.ld
    DFLAGS := $(DFLAGS) -L-L$(STM32_LD_DIR)
    # Board facts ride in as link-time constants: the HSE crystal in Hz (0 runs on HSI), and a
    # button held at reset to enter the ROM bootloader, as port * 16 + pin | active_high << 8.
    ifdef STM32_HSE_HZ
        DFLAGS := $(DFLAGS) -L--defsym=__stm32_hse_hz=$(STM32_HSE_HZ)
    endif
    ifdef STM32_DFU_BUTTON
        DFLAGS := $(DFLAGS) -L--defsym=__stm32_dfu_button=$(STM32_DFU_BUTTON)
    endif
endif
ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
    BK7231_LD_DIR := $(URT_ROOT)platforms/bk7231
    BAREMETAL_LD_DEPS := $(BK7231_LD_DIR)/bk7231_common.ld
    DFLAGS := $(DFLAGS) -L-L$(BK7231_LD_DIR) -d-version=Beken -d-version=CRuntime_Picolibc
    ifeq ($(PLATFORM),bk7231t)
        DFLAGS := $(DFLAGS) -d-version=BK7231T
    else
        DFLAGS := $(DFLAGS) -d-version=$(if $(filter bk7238,$(PLATFORM)),BK7238,BK7231N) -d-version=BekenNative -L--wrap=ke_mgmt_packet_tx -L--wrap=me_check_rc -L--wrap=me_tx_cfm_singleton -L--wrap=rwm_tx_confirm -L--wrap=rwnxl_reset_handle -L--wrap=rxu_cntrl_frame_handle -L--wrap=vif_mgmt_unregister
        DFLAGS := $(DFLAGS) $(if $(filter bk7238,$(PLATFORM)),-L--wrap=me_update_buffer_control)
        DFLAGS := $(DFLAGS) -L--wrap=ble_send_msg -L--wrap=os_zalloc -L--wrap=platform_reset -L--wrap=rwip_eif_get
    endif
    DFLAGS := $(DFLAGS) -L--wrap=app_set_sema -L--wrap=bk_printf
    DFLAGS := $(DFLAGS) -L--wrap=bmsg_ioctl_sender -L--wrap=bmsg_is_empty
    DFLAGS := $(DFLAGS) -L--wrap=bmsg_null_sender -L--wrap=bmsg_rx_sender
    DFLAGS := $(DFLAGS) -L--wrap=printf -L--wrap=rwm_upload_data
    DFLAGS := $(DFLAGS) -L--wrap=txl_cntrl_push
    DFLAGS := $(DFLAGS) -L--wrap=sta_mgmt_add_key -L--wrap=vif_mgmt_add_key
endif

# Chip-specific versions
ifeq ($(PLATFORM),esp8266)
    DFLAGS := $(DFLAGS) -d-version=ESP8266
else ifeq ($(PLATFORM),esp32)
    DFLAGS := $(DFLAGS) -d-version=ESP32
else ifeq ($(PLATFORM),esp32-s2)
    DFLAGS := $(DFLAGS) -d-version=ESP32_S2
else ifeq ($(PLATFORM),esp32-s3)
    DFLAGS := $(DFLAGS) -d-version=ESP32_S3
else ifeq ($(PLATFORM),esp32-s31)
    DFLAGS := $(DFLAGS) -d-version=ESP32_S31
else ifeq ($(PLATFORM),esp32-c2)
    DFLAGS := $(DFLAGS) -d-version=ESP32_C2
else ifeq ($(PLATFORM),esp32-c3)
    DFLAGS := $(DFLAGS) -d-version=ESP32_C3
else ifeq ($(PLATFORM),esp32-c5)
    DFLAGS := $(DFLAGS) -d-version=ESP32_C5
else ifeq ($(PLATFORM),esp32-c6)
    DFLAGS := $(DFLAGS) -d-version=ESP32_C6
else ifeq ($(PLATFORM),esp32-h2)
    DFLAGS := $(DFLAGS) -d-version=ESP32_H2
else ifneq ($(filter esp32-p4 esp32-p4x,$(PLATFORM)),)
    # The revisions differ in register map and ISA extensions, not in anything the
    # D side sees: it reaches the hardware through ESP-IDF and targets the base ISA.
    DFLAGS := $(DFLAGS) -d-version=ESP32_P4
endif

# IP stack: windows/linux drive the host kernel's network stack by default;
# every other target has no host stack and falls back to URT's in-tree stack.
# Override either default on the command line (e.g. USE_INTERNAL_IP_STACK=1).
ifeq ($(USE_INTERNAL_IP_STACK),)
  ifeq ($(filter windows linux,$(OS)),)
    USE_INTERNAL_IP_STACK := 1
  else
    USE_INTERNAL_IP_STACK := 0
  endif
endif
ifeq ($(USE_INTERNAL_IP_STACK),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)UseInternalIPStack
else ifeq ($(USE_LWIP),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)lwIP
endif

# An EMAC is only a network port where a board wires a PHY to it, so the driver is a
# board decision, never a chip default. One switch feeds both the D driver and the C shim.
ifeq ($(USE_ETHERNET),)
    USE_ETHERNET := 0
endif
ifeq ($(USE_ETHERNET),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)UseEthernet
endif

ifeq ($(CONFIG),unittest)
    DFLAGS := $(DFLAGS) -unittest
endif

# =======================================================================
# Compiler configuration -- triple, mattr, link flags
# =======================================================================

ifeq ($(COMPILER),ldc)
    # Prefer dlang-installer LDC (avoids system package conflicts with cross-compile)
    DC := $(lastword $(sort $(wildcard $(HOME)/dlang/ldc-*/bin/ldc2)))
    DC := $(if $(DC),$(DC),ldc2)

    # Strip druntime/phobos -- URT brings its own object.d and runtime support.
    # OpenWatt's ldc2.conf does the same via `switches = ["-defaultlib="]` for
    # builds invoked from its tree; setting it here too means URT-standalone
    # builds (e.g. URT's own CI) don't need their own ldc2.conf.
    #
    # -frame-pointer=all: keep the frame pointer in every function. URT's
    # exception/unwind machinery walks EBP/RBP chains directly (notably on
    # x86 Windows SEH and bare-metal stack-trace capture); leaf-FPO would
    # leave gaps and crash the walker. Skipped for Espressif targets, which
    # use libgcc _Unwind_Backtrace (DWARF) and have no FP-chain walker --
    # and where the attribute also triggers an Xtensa LLVM register
    # scavenger bug at -O>=1 (LLVM_BUG_5_REGSCAVENGER_SPILL).
    DFLAGS := $(DFLAGS) -defaultlib= -I $(URT_SRCDIR)
    ifneq ($(filter esp%,$(PLATFORM)),)
        # ESP32 family: DWARF unwind, no FP-chain walking.
    else
        DFLAGS := $(DFLAGS) -frame-pointer=all
    endif

    ifeq ($(ARCH),x86_64)
#        DFLAGS := $(DFLAGS) -mtriple=x86_64-linux-gnu
    else ifeq ($(ARCH),x86)
        ifeq ($(OS),windows)
            DFLAGS := $(DFLAGS) -mtriple=i686-windows-msvc
        else
            # ImportC needs the GCC float128 shim for 32-bit glibc headers.
            DFLAGS := $(DFLAGS) -mtriple=i686-linux-gnu -gcc=gcc
        endif
    else ifeq ($(ARCH),arm64)
        ifdef MARCH
            DFLAGS := $(DFLAGS) -mcpu=$(MARCH)
        endif
        ifneq ($(filter freertos baremetal,$(OS)),)
            DFLAGS := $(DFLAGS) -mtriple=aarch64-none-elf
        else ifeq ($(OS),windows)
            DFLAGS := $(DFLAGS) -mtriple=aarch64-windows-msvc
        else
            DFLAGS := $(DFLAGS) -mtriple=aarch64-linux-gnu
            # Cross-compile linker, fully static for minimal container size
            DFLAGS := $(DFLAGS) -gcc=aarch64-linux-gnu-gcc -static -L-static
        endif
    else ifeq ($(ARCH),thumb)
        ifeq ($(MARCH),cortex-m0plus)
            DFLAGS := $(DFLAGS) -mtriple=thumbv6m-none-eabi -gcc=arm-none-eabi-gcc
        else ifeq ($(MARCH),cortex-m33)
            DFLAGS := $(DFLAGS) -mtriple=thumbv8m.main-none-$(if $(filter soft,$(MABI)),eabi,eabihf) -gcc=arm-none-eabi-gcc
        else
            DFLAGS := $(DFLAGS) -mtriple=thumbv7em-none-eabihf -gcc=arm-none-eabi-gcc
        endif
        # LDC needs an explicit float ABI to match libc.
        DFLAGS := $(DFLAGS) -float-abi=$(or $(MABI),hard)
        ifdef MARCH
            DFLAGS := $(DFLAGS) -mcpu=$(MARCH)
        endif
    else ifeq ($(ARCH),arm)
        ifeq ($(OS),baremetal)
          ifeq ($(MARCH),arm968e-s)
            # ARMv5TE has no atomic instructions -- single-thread model
            # makes LLVM lower atomics to plain loads/stores; urt.atomic
            # masks interrupts around the read-modify-writes
            DFLAGS := $(DFLAGS) -mtriple=$(if $(filter bk7231n bk7238,$(PLATFORM)),thumb,arm)v5te-none-eabi -float-abi=soft --thread-model=single
          else ifeq ($(MABI),soft)
            DFLAGS := $(DFLAGS) -mtriple=armv7a-none-eabi -float-abi=soft -relocation-model=static
          else
            DFLAGS := $(DFLAGS) -mtriple=arm-none-eabihf
          endif
        else ifeq ($(OS),freertos)
            DFLAGS := $(DFLAGS) -mtriple=arm-none-eabihf
        else ifeq ($(OS),windows)
            DFLAGS := $(DFLAGS) -mtriple=armv7-windows-msvc
        else
            DFLAGS := $(DFLAGS) -mtriple=armv7-linux-gnueabihf
        endif
        DFLAGS := $(DFLAGS) -gcc=arm-none-eabi-gcc
        ifdef MARCH
            DFLAGS := $(DFLAGS) -mcpu=$(MARCH)
        endif
        ifdef MATTR
            DFLAGS := $(DFLAGS) -mattr=$(MATTR)
        endif
    else ifeq ($(ARCH),riscv64)
        DFLAGS := $(DFLAGS) -mtriple=riscv64-unknown-elf -gcc=riscv64-unknown-elf-gcc -code-model=medium
        DFLAGS := $(DFLAGS) -mattr=$(MATTR)
        # ImportC needs picolibc headers for C imports (stdio.h etc.)
        PICOLIBC_INCLUDE := $(firstword $(wildcard /usr/riscv64-unknown-elf/include /usr/lib/picolibc/riscv64-unknown-elf/include))
        DFLAGS := $(DFLAGS) $(if $(PICOLIBC_INCLUDE),-P=-isystem -P=$(PICOLIBC_INCLUDE))
    else ifeq ($(ARCH),riscv)
        RISCV32_GCC ?= $(or $(if $(ESPRESSIF_RISCV32_BIN),$(ESPRESSIF_RISCV32_BIN)/riscv32-esp-elf-gcc),$(shell which riscv32-esp-elf-gcc 2>/dev/null),riscv64-unknown-elf-gcc)
        DFLAGS := $(DFLAGS) -mtriple=riscv32-unknown-elf -gcc=$(RISCV32_GCC)
        DFLAGS := $(DFLAGS) -mattr=$(MATTR) -mabi=$(MABI)
        ifeq ($(OS),freertos)
          ifneq ($(filter esp%,$(PLATFORM)),)
            # Allocate D TLS lazily instead of charging every IDF task stack.
            DFLAGS := $(DFLAGS) -emulated-tls
          endif
        endif
        ifeq ($(PROCESSOR),e902)
            DFLAGS := $(DFLAGS) -d-version=RISCV32E
        endif
    else ifeq ($(ARCH),mipsel)
        # No TLS register to rely on in kernel mode (UserLocal is optional in r2), so TLS is emulated.
        DFLAGS := $(DFLAGS) -mtriple=mipsel-unknown-elf -mcpu=$(MARCH) -float-abi=soft -relocation-model=static -mattr=+noabicalls -emulated-tls
        DFLAGS := $(DFLAGS) -gcc=$(MIPSEL_GCC) -P=-nostdinc -P=-isystem -P=$(MIPSEL_SYSROOT)/include
    else ifeq ($(ARCH),xtensa)
        # Xtensa -- requires Espressif toolchain (chip-specific GCC wrappers).
        # Two-stage codegen: LDC emits bitcode, Espressif's llc does codegen
        # (upstream LLVM Xtensa backend crashes on invoke+landingpad at -O1+).
        XTENSA_GCC_DIR ?= $(or $(if $(ESPRESSIF_XTENSA_BIN),$(ESPRESSIF_XTENSA_BIN)/),$(dir $(shell which xtensa-esp-elf-gcc 2>/dev/null)))
        # Base features common to all ESP32 Xtensa cores (LX6, S2 LX7, S3 LX7).
        # +fp and +loop are NOT universal -- S2 lacks both.
        XTENSA_MATTR := -mattr=+density,+mul16,+mul32,+mul32high,+div32 \
            -mattr=+sext,+nsa,+clamps,+minmax,+bool \
            -mattr=+windowed,+threadptr \
            -mattr=+exception,+interrupt,+highpriinterrupts,+debug
        ifdef MATTR
            XTENSA_MATTR := $(XTENSA_MATTR) -mattr=$(MATTR)
        endif
        # Workarounds:
        # - single-thread model: no atomic instructions, lower atomics to plain loads/stores
        # - emulated TLS: @TPOFF symbol suffixes incompatible with GNU ld
        # - align-all-functions=2: ensures 4-byte alignment for l32r literal targets
        DFLAGS := $(DFLAGS) -mtriple=xtensa-none-elf --thread-model=single -emulated-tls \
            --align-all-functions=2 $(XTENSA_MATTR) \
            -gcc=$(XTENSA_GCC_DIR)$(XTENSA_GCC)
        ifdef XTENSA_LLC_EXTRA_MATTR
            XTENSA_MATTR := $(XTENSA_MATTR) -mattr=$(XTENSA_LLC_EXTRA_MATTR)
        endif
        ESPRESSIF_LLC := $(lastword $(sort $(wildcard $(HOME)/.espressif/tools/esp-clang/*/esp-clang/bin/llc)))
        XTENSA_TWO_STAGE := 1
    else
        $(error "Unsupported ARCH: $(ARCH)")
    endif

    # ARMv7-M and later take unaligned word and halfword LDR/STR; ARMv5 and ARMv6-M take none.
    # No ARM core takes unaligned LDRD/STRD, LDM/STM or FP accesses, so every part must say which.
    ifneq ($(filter arm thumb,$(ARCH)),)
        ifeq ($(OS),baremetal)
            ifeq ($(filter 0 1,$(STRICT_ALIGN)),)
                $(error PLATFORM=$(PLATFORM) must declare STRICT_ALIGN := 0 or 1)
            endif
        endif
        ifeq ($(STRICT_ALIGN),1)
            DFLAGS := $(DFLAGS) -mattr=+strict-align $(VERSION_FLAG)StrictAlign
        endif
    endif

    # Embedded baremetal: assemble cross-gcc flags + libc/libm/libgcc paths.
    # Caller supplies BAREMETAL_LD (linker script) -- without it we emit `-c`
    # (compile-only; sufficient for CI link-check of URT-only builds).
    ifneq ($(filter freertos baremetal,$(OS)),)
      ifeq ($(PLATFORM),bl808)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/bl808_m0
        BAREMETAL_SRCS := start.S
      else ifeq ($(PLATFORM),bl808_d0)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/bl808_d0
        BAREMETAL_SRCS := start.S
      else ifeq ($(PLATFORM),bl618)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/bl618
        BAREMETAL_SRCS := start.S
      else ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/bk7231
        BAREMETAL_SRCS := start.S boot_handlers.S $(if $(filter bk7231t,$(PLATFORM)),portasm.s)
      else ifeq ($(PLATFORM),rtl8720)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/ameba
        BAREMETAL_SRCS := start.S
      else ifneq ($(filter bk7239n bk7258,$(PLATFORM)),)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/bk7258
        BAREMETAL_SRCS := start.S
      else ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/rp2
        BAREMETAL_SRCS := start.S
        ifeq ($(PLATFORM),rp2040)
          BAREMETAL_SRCS += atomic.c
        endif
      else ifeq ($(PLATFORM),ch32v307)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/ch32
        BAREMETAL_SRCS := start.S
      else ifdef STM32_VARIANT
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/stm32
        BAREMETAL_SRCS := start.S
      else ifeq ($(PLATFORM),mt7621)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/mt7621
        BAREMETAL_SRCS := start.S
      else ifeq ($(PLATFORM),ipq4018)
        BAREMETAL_DIR  := $(URT_SRCDIR)/urt/driver/ipq4018
        BAREMETAL_SRCS := start.S memory.S
      endif

      # ARM64 builds vendor C objects even when the caller owns startup and linking.
      ifneq ($(strip $(BAREMETAL_DIR) $(filter arm64,$(ARCH))),)
        ifeq ($(ARCH),arm)
          BAREMETAL_GCC    := arm-none-eabi-gcc
          BAREMETAL_NM     := arm-none-eabi-nm
          BAREMETAL_CFLAGS := -mcpu=$(MARCH) -marm -mfloat-abi=$(MABI) $(if $(filter 1,$(STRICT_ALIGN)),-mno-unaligned-access)
          ifeq ($(PLATFORM),bk7238)
            BAREMETAL_CFLAGS += -DBK7238 -DBEKEN_NATIVE
          else ifeq ($(PLATFORM),bk7231n)
            BAREMETAL_CFLAGS += -DBEKEN_NATIVE
          endif
        else ifeq ($(ARCH),thumb)
          BAREMETAL_GCC    := arm-none-eabi-gcc
          BAREMETAL_NM     := arm-none-eabi-nm
          ifeq ($(MARCH),cortex-m0plus)
            BAREMETAL_CFLAGS := -mcpu=$(MARCH) -mthumb -mfloat-abi=soft -ffunction-sections
          else ifeq ($(MABI),soft)
            BAREMETAL_CFLAGS := -mcpu=$(MARCH)+nofp -mthumb -mfloat-abi=soft
          else
            MFPU ?= fpv5-sp-d16
            BAREMETAL_CFLAGS := -mcpu=$(MARCH) -mthumb -mfloat-abi=hard -mfpu=$(MFPU)
          endif
        else ifeq ($(ARCH),arm64)
          BAREMETAL_GCC    ?= aarch64-none-elf-gcc
          BAREMETAL_CFLAGS := $(if $(MARCH),-mcpu=$(MARCH))
        else ifeq ($(ARCH),mipsel)
          BAREMETAL_GCC    := $(MIPSEL_GCC)
          BAREMETAL_NM     := $(MIPSEL_GCC:-gcc=-nm)
          BAREMETAL_CFLAGS := -march=$(MARCH) -EL -msoft-float -G0 -fno-pic -mno-abicalls -nostdinc -isystem $(shell $(MIPSEL_GCC) -print-file-name=include) -isystem $(shell $(MIPSEL_GCC) -print-file-name=include-fixed) -isystem $(MIPSEL_SYSROOT)/include
          BAREMETAL_LIBC   := $(MIPSEL_SYSROOT)/lib/libc.a
          BAREMETAL_LIBM   := $(MIPSEL_SYSROOT)/lib/libm.a
          BAREMETAL_LIBGCC := $(MIPSEL_SYSROOT)/lib/libclang_rt.builtins.a
        else
          BAREMETAL_GCC    := riscv64-unknown-elf-gcc
          BAREMETAL_NM     := riscv64-unknown-elf-nm
          BAREMETAL_CFLAGS := -march=$(MARCH) -mabi=$(MABI)
        endif
      endif

      # A bare cross-gcc finds hosted headers (assert.h, string.h) for vendor C only through picolibc's specs.
      ifneq ($(and $(BAREMETAL_GCC),$(URT_BUILDING)),)
        PICOLIBC_SPECS_FILE := $(filter /%,$(shell $(BAREMETAL_GCC) --print-file-name=picolibc.specs 2>/dev/null))
        BAREMETAL_SPECS     := $(if $(PICOLIBC_SPECS_FILE),--specs=picolibc.specs)
      endif

      ifdef BAREMETAL_DIR
        ifneq ($(URT_BUILDING),)
        BAREMETAL_LIBGCC ?= $(shell $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) --print-libgcc-file-name)
        # picolibc and nothing else: urt's C bindings follow its ABI (CRuntime_Picolibc). Debian makes it
        # the sysroot; Ubuntu keeps it outside, where --print-file-name finds newlib instead.
        PICOLIBC_MULTIDIR := $(shell $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) --print-multi-directory 2>/dev/null)
        ifndef BAREMETAL_LIBC
        PICOLIBC_ROOT    := $(patsubst %/include/picolibc.h,%,$(firstword $(wildcard $(addsuffix /include/picolibc.h,/usr/lib/picolibc/$(BAREMETAL_GCC:-gcc=) $(abspath $(dir $(PICOLIBC_SPECS_FILE))..)))))
        BAREMETAL_LIBC   := $(if $(PICOLIBC_ROOT),$(wildcard $(PICOLIBC_ROOT)/lib/$(PICOLIBC_MULTIDIR)/libc.a))
        BAREMETAL_LIBM   := $(if $(PICOLIBC_ROOT),$(wildcard $(PICOLIBC_ROOT)/lib/$(PICOLIBC_MULTIDIR)/libm.a))
        ifeq ($(BAREMETAL_LIBC),)
          $(error No picolibc for $(BAREMETAL_GCC) $(BAREMETAL_CFLAGS); install picolibc, or set BAREMETAL_LIBC and BAREMETAL_LIBM)
        endif
        endif
        endif
        # Caller adds: -L-T<linker_script> + any vendor blob archives.
        # TODO: drop -L--allow-multiple-definition once we migrate intentional
        # blob-symbol overrides (currently bl_sleep_check) to -L--wrap=<sym>.
        # The flag silently hides shadow-stub bugs (see bl808_m0/wifi.d for
        # the history of bl_init/bl_pm_ops_register/bl_nap_calculate/bl_reset_evt
        # accidental shadows). Re-enable the strict link periodically by
        # commenting this out and running clean to catch new shadows.
        DFLAGS := $(DFLAGS) -L--gc-sections -L--allow-multiple-definition --link-internally -L-z -Lnorelro -L$(BAREMETAL_LIBC) -L$(BAREMETAL_LIBM) -L$(BAREMETAL_LIBGCC)

      else ifeq ($(ARCH),xtensa)
        # Xtensa: emit LLVM bitcode for two-stage codegen via Espressif's llc
        # (upstream LLVM Xtensa backend crashes on invoke+landingpad at -O1+).
        DFLAGS := $(DFLAGS) --output-bc
      else
        # No link script wired up (e.g. ESP RISC-V variants without ESP-IDF):
        # compile-only object output.
        DFLAGS := $(DFLAGS) -c
      endif
    endif

    # Embedded targets are flash-constrained, except routers, which have room to be fast.
    OPTIMISE := -O3
    ifeq ($(filter mt7621 ipq4018 ipq6010,$(PLATFORM)),)
      ifneq ($(filter 1,$(TINY))$(filter freertos baremetal,$(OS)),)
        # LDC's -Oz does not mark functions for size, and code generation goes by those marks.
        OPTIMISE := -Oz --force-attribute=optsize --force-attribute=minsize
      endif
    endif

    ifeq ($(CONFIG),release)
        DFLAGS := $(DFLAGS) -release --enable-asserts $(OPTIMISE) -enable-inlining
    else ifdef BAREMETAL_DIR
        # Embedded debug/unittest: still optimize to fit in firmware partition
        DFLAGS := $(DFLAGS) --enable-asserts $(if $(filter ch32v307,$(PLATFORM)),$(OPTIMISE),-O2) -enable-inlining
    else ifneq ($(filter freertos baremetal,$(OS)),)
        DFLAGS := $(DFLAGS) --enable-asserts $(OPTIMISE) -enable-inlining -d-debug
    else
        # Frame pointers required for x86/x86_64 crash-handler RBP walk;
        # other arches use _Unwind_Backtrace and don't care.
        DFLAGS := $(DFLAGS) -g -d-debug -frame-pointer=all
    endif
    DFLAGS := $(DFLAGS) --enable-invariants=false

else ifeq ($(COMPILER),dmd)
    DC ?= dmd

    # Strip druntime/phobos, use URT's own object.d.
    # Consumers may need to prepend their own -I to shadow druntime's
    # __importc_builtins.di (e.g. OpenWatt's third_party/dmd/ for MSVC va_list).
    DFLAGS := $(DFLAGS) -defaultlib= -I=$(URT_SRCDIR)

    ifeq ($(ARCH),x86_64)
#        DFLAGS := $(DFLAGS) -m64
    else ifeq ($(ARCH),x86)
        DFLAGS := $(DFLAGS) -m32
    else
        $(error "DMD: unsupported ARCH=$(ARCH) for PLATFORM=$(PLATFORM) (use COMPILER=ldc)")
    endif

    ifeq ($(CONFIG),release)
        DFLAGS := $(DFLAGS) -release -check=assert=on -O -inline
    else
        DFLAGS := $(DFLAGS) -g -debug
    endif
    DFLAGS := $(DFLAGS) -check=invariant=off
else
    $(error "Unknown D compiler: $(COMPILER)")
endif

# uRT class hierarchies do not provide an exception downcast contract.
NOEXCEPTIONS ?= 1

ifeq ($(NOEXCEPTIONS),1)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)NoExceptions
    ifeq ($(COMPILER),ldc)
        DFLAGS := $(DFLAGS) --fno-exceptions
    endif

    # Only safe where the backtrace does not walk them: posix ARM/AArch64/
    # RISC-V and Espressif capture via _Unwind_Backtrace and keep theirs.
    NOEH_DISCARD := 0
    ifdef BAREMETAL_DIR
        NOEH_DISCARD := 1
    endif
    # The CH32 script discards them itself.
    ifeq ($(PLATFORM),ch32v307)
        NOEH_DISCARD := 0
    endif
    ifeq ($(OS),linux)
      ifneq ($(filter x86 x86_64,$(ARCH)),)
        NOEH_DISCARD := 1
      endif
    endif
    ifeq ($(COMPILER),ldc)
      ifeq ($(NOEH_DISCARD),1)
        DFLAGS := $(DFLAGS) -L-T$(URT_ROOT)platforms/noeh.ld
      endif
    endif
endif

# Derived build dirs (BUILDNAME/CONFIG resolved above). Consumers inherit these
# and own only TARGETNAME/TARGET. Defined before the vendor.mk import, whose
# compile-rule targets need OBJDIR.
OBJDIR    ?= obj/$(BUILDNAME)_$(CONFIG)
TARGETDIR ?= bin/$(BUILDNAME)_$(CONFIG)
BUILD_CONFIG_DIR := $(OBJDIR)/config

# Build facts reach D as string imports from BUILD_CONFIG_DIR, each rewritten only when it changes:
# "build_id", the consuming project's revision, and "cpu_hz" where a board fixes its clock.
ifneq ($(URT_BUILDING),)
    URT_BUILD_FACTS := $(shell sh $(URT_ROOT)tools/build_facts.sh $(BUILD_CONFIG_DIR) '$(BUILD_ID)' '$(CPU_HZ)' '$(if $(CLASSINFO_VTBL),,$(DC))')
    BUILD_ID := $(wordlist 2,$(words $(URT_BUILD_FACTS)),$(URT_BUILD_FACTS))
    ifndef CLASSINFO_VTBL
        CLASSINFO_VTBL := $(filter true false,$(firstword $(URT_BUILD_FACTS)))
    endif
endif

# TRANSITIONAL, delete ASAP with object.d's ClassInfoNoVtbl: dmd#24027 dropped ClassInfo/Interface.vtbl, and __VERSION__ cannot
# tell old from new layouts, so ask the compiler's own druntime. Remove once DMD 2.115 and an LDC on its frontend are the minimum.
ifeq ($(CLASSINFO_VTBL),false)
    DFLAGS := $(DFLAGS) $(VERSION_FLAG)ClassInfoNoVtbl
else ifneq ($(URT_BUILDING),)
    ifneq ($(CLASSINFO_VTBL),true)
        $(warning could not probe the ClassInfo layout of $(DC); assuming it has vtbl, pass CLASSINFO_VTBL=false if it does not)
    endif
endif

# User-specified D version idents, comma-separated (e.g. VERSIONS=Foo,Bar)
ifdef VERSIONS
    comma := ,
    empty :=
    space := $(empty) $(empty)
    DFLAGS := $(DFLAGS) $(addprefix $(VERSION_FLAG),$(subst $(comma),$(space),$(VERSIONS)))
endif

DFLAGS := $(DFLAGS) -J=$(BUILD_CONFIG_DIR)

# Bouffalo vendor C deps: paths, $(VENDOR_OBJS), compile rules and -L/-I.
# Consumers just link $(VENDOR_OBJS); the per-blob lists stay private.
include $(URT_ROOT)vendor.mk
