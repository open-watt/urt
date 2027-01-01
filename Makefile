URT_SRCDIR := src

include platforms.mk

# =======================================================================
# Build mode
#
# Host (windows/linux/freebsd):
#   default        -> static lib (liburt.a / urt.lib)
#   CONFIG=unittest -> standalone test exe
#
# Cross (freertos/baremetal):
#   CONFIG=unittest -> flashable test image (.bin via objcopy), using URT's
#                     in-tree linker script (platforms/<chip>/<chip>.ld)
#   default         -> compile-only (.o for non-ESP, .bc for ESP)
#   ESP             -> always .bc, no link possible without ESP-IDF
# =======================================================================

# OBJDIR/TARGETDIR and the vendor.mk import come from platforms.mk.

# Linker script selection for cross-target unittest builds (ESP excluded --
# no ESP-IDF on build slave). platforms.mk falls back to compile-only when
# BAREMETAL_LD isn't set.
ifeq ($(CONFIG),unittest)
  ifeq ($(PLATFORM),bl808)
    BAREMETAL_LD := platforms/bl808_m0/bl808_m0.ld
  else ifeq ($(PLATFORM),bl808_d0)
    BAREMETAL_LD := platforms/bl808_d0/bl808_d0.ld
  else ifeq ($(PLATFORM),bl618)
    BAREMETAL_LD := platforms/bl618/bl618.ld
    # The vendor's radio libraries need its SDK, and this image only has to link.
    DFLAGS := $(DFLAGS) $(patsubst %,-L--defsym=%=0,bl618_client bl618_send_ethernet bl618_set_frame_receiver cntrl_link \
        fhost_set_vif_type interrupt0_handler pbuf_copy_partial rfparam_init wifi_main wifi_mgmr_ap_mac_get wifi_mgmr_ap_stop \
        wifi_mgmr_set_country_code wifi_mgmr_sniffer_disable wifi_mgmr_sniffer_enable wifi_mgmr_sta_channel_get \
        wifi_mgmr_sta_get_bssid wifi_mgmr_sta_mac_get wifi_sta_disconnect)
  else ifneq ($(filter $(BK7231_PLATFORMS),$(PLATFORM)),)
    BAREMETAL_LD := platforms/bk7231/$(PLATFORM).ld
    DFLAGS := $(DFLAGS) -L--defsym=__test_stack_size=16384
  else ifeq ($(PLATFORM),rtl8720)
    BAREMETAL_LD := platforms/ameba/rtl8720.ld
    BAREMETAL_LD_DEPS := tools/pack_amebad.py
    # No test starts the radio, so ask for its driver by name to check how it links.
    DFLAGS := $(DFLAGS) $(addprefix -L--undefined=,rltk_wlan_init rltk_wlan_start rltk_wlan_deinit rltk_wlan_control)
  else ifneq ($(filter bk7239n bk7258,$(PLATFORM)),)
    BAREMETAL_LD := platforms/$(PLATFORM)/$(PLATFORM).ld
    BAREMETAL_LD_DEPS := tools/pack_bk7258.py
  else ifneq ($(filter rp2040 rp2350,$(PLATFORM)),)
    BAREMETAL_LD := platforms/rp2/rp2.ld
  else ifeq ($(PLATFORM),ch32v307)
    BAREMETAL_LD := $(CH32_LD)
  else ifdef STM32_VARIANT
    BAREMETAL_LD := $(STM32_LD)
  else ifeq ($(PLATFORM),mt7621)
    BAREMETAL_LD := platforms/mt7621/mt7621.ld
    DFLAGS := $(DFLAGS) -L--defsym=__ram_size=64M
  else ifeq ($(PLATFORM),ipq4018)
    BAREMETAL_LD := platforms/ipq4018/ipq4018.ld
    DFLAGS := $(DFLAGS) -L--defsym=runtime_base=0x80208000 -L--defsym=runtime_ram_size=0x6df8000 -L--defsym=ddr_size=128M
  endif
  ifdef BAREMETAL_LD
    DFLAGS := $(DFLAGS) -L-T$(BAREMETAL_LD) -main
  endif
endif

# Resolve build mode + target file
ifneq ($(filter freertos baremetal,$(OS)),)
  ifdef BAREMETAL_LD
    BUILD_MODE := embedded-exe
    TARGETNAME := urt_test
    TARGET     := $(TARGETDIR)/$(TARGETNAME)
    BUILD_CMD_FLAGS :=
  else ifeq ($(ARCH),xtensa)
    # Xtensa: bitcode for downstream Espressif llc / ESP-IDF
    BUILD_MODE := bitcode
    TARGETNAME := urt$(if $(filter unittest,$(CONFIG)),_test)
    TARGET     := $(OBJDIR)/$(TARGETNAME).bc
    BUILD_CMD_FLAGS :=
  else
    # No linker script + non-Xtensa cross: compile-only object
    BUILD_MODE := compile-only
    TARGETNAME := urt$(if $(filter unittest,$(CONFIG)),_test)
    TARGET     := $(OBJDIR)/$(TARGETNAME).o
    BUILD_CMD_FLAGS :=
  endif
else ifeq ($(CONFIG),unittest)
  BUILD_MODE := exe
  TARGETNAME := urt_test
  BUILD_CMD_FLAGS := -main
  ifeq ($(OS),windows)
    TARGET := $(TARGETDIR)/$(TARGETNAME).exe
  else
    TARGET := $(TARGETDIR)/$(TARGETNAME)
  endif
else
  BUILD_MODE := lib
  TARGETNAME := urt
  BUILD_CMD_FLAGS := -lib
  ifeq ($(OS),windows)
    TARGET := $(TARGETDIR)/$(TARGETNAME).lib
  else
    TARGET := $(TARGETDIR)/lib$(TARGETNAME).a
  endif
endif

DEPFILE := $(OBJDIR)/$(TARGETNAME).d

# objcopy for embedded-exe -> .bin (derive from cross-gcc path)
ifeq ($(BUILD_MODE),embedded-exe)
  ifneq ($(filter arm thumb,$(ARCH)),)
    BAREMETAL_OBJCOPY := arm-none-eabi-objcopy
    OBJCOPY_FLAGS     := -R .bss -R .tbss -R '.tbss.*' -R .ARM.attributes -R '.debug*'
  else ifeq ($(ARCH),mipsel)
    BAREMETAL_OBJCOPY := $(MIPSEL_GCC:-gcc=-objcopy)
    OBJCOPY_FLAGS     :=
  else
    BAREMETAL_OBJCOPY := riscv64-unknown-elf-objcopy
    OBJCOPY_FLAGS     :=
  endif

  BAREMETAL_OBJS   := $(patsubst %.s,$(OBJDIR)/%.o,$(patsubst %.S,$(OBJDIR)/%.o,$(patsubst %.c,$(OBJDIR)/%.o,$(BAREMETAL_SRCS))))
  BAREMETAL_CFLAGS := $(BAREMETAL_CFLAGS) -ffreestanding -O2

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.S
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.c
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<

$(OBJDIR)/%.o: $(BAREMETAL_DIR)/%.s
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@ $<
endif

# Vendor C deps ($(BL_*_OBJS) / $(MBEDTLS_OBJS)) come from vendor.mk.

# =======================================================================
# Build rule
# =======================================================================

FLAGSTAMP = $(OBJDIR)/build.flags

$(TARGET): $(BAREMETAL_OBJS) $(VENDOR_OBJS) $(URT_SOURCES) $(BAREMETAL_LD) $(BAREMETAL_LD_DEPS) $(BUILD_CONFIG_DIR)/build_id \
    $(if $(RAM_IMAGE),$(RAM_IMAGE_PACKER))
	mkdir -p $(OBJDIR) $(TARGETDIR)
ifeq ($(COMPILER),ldc)
	"$(DC)" $(DFLAGS) $(BUILD_CMD_FLAGS) -of$(TARGET) -od$(OBJDIR) -deps=$(DEPFILE) $(BAREMETAL_OBJS) $(VENDOR_OBJS) $(URT_SOURCES)
else ifeq ($(COMPILER),dmd)
ifeq ($(BUILD_MODE),lib)
	"$(DC)" $(DFLAGS) $(BUILD_CMD_FLAGS) -of$(OBJDIR)/$(notdir $(TARGET)) -od$(OBJDIR) -makedeps $(URT_SOURCES) > $(DEPFILE)
	mv "$(OBJDIR)/$(notdir $(TARGET))" "$(TARGETDIR)"
else
	"$(DC)" $(DFLAGS) $(BUILD_CMD_FLAGS) -of$(TARGET) -od$(OBJDIR) -makedeps $(URT_SOURCES) > $(DEPFILE)
endif
endif
ifeq ($(BUILD_MODE),embedded-exe)
ifeq ($(PLATFORM),rtl8720)
	python3 tools/pack_amebad.py $(BAREMETAL_OBJCOPY) $(TARGET) $(TARGETDIR)/$(TARGETNAME).bin
else ifneq ($(filter bk7239n bk7258,$(PLATFORM)),)
	python3 tools/pack_bk7258.py $(BAREMETAL_OBJCOPY) $(TARGET) $(TARGETDIR)/$(TARGETNAME).bin
else
	$(BAREMETAL_OBJCOPY) -O binary $(OBJCOPY_FLAGS) $(TARGET) $(TARGETDIR)/$(TARGETNAME).bin
endif
ifdef RAM_IMAGE
	python3 $(RAM_IMAGE_PACKER) --nm $(BAREMETAL_NM) --format $(RAM_IMAGE) $(TARGET) $(TARGETDIR)/$(TARGETNAME).bin
endif
endif
	@printf '%s' '$(BUILD_FLAGS)' > $(FLAGSTAMP)

# =======================================================================
# CI: build the full cross-target matrix
#
# Embedded targets produce flashable urt_test images (.bin); ESP variants
# produce LLVM bitcode (no ESP-IDF on build slave). Catches submodule-bump
# breakage before downstream projects update.
# =======================================================================

CI_PLATFORMS := \
    esp32 esp32-s2 esp32-s3 esp32-c2 esp32-c3 esp32-c5 esp32-c6 esp32-h2 esp32-p4 \
    bl618 bk7231n bk7231t bk7239n bk7258 rtl8720 rp2350 ch32v307 stm32f4 stm32f7 stm32h7 bl808 bl808_d0

.PHONY: check-no-rtti
check-no-rtti:
ifeq ($(COMPILER),ldc)
	mkdir -p $(OBJDIR)
	"$(DC)" $(DFLAGS) -unittest --fno-rtti --fno-moduleinfo -c -singleobj -of$(OBJDIR)/no-rtti.o src/urt/meta/nullable.d src/urt/mem/package.d src/urt/internal/sys/windows/winsock2.d
else
	$(error check-no-rtti requires COMPILER=ldc)
endif

.PHONY: ci-build
ci-build:
	@set -e; for p in $(CI_PLATFORMS); do \
	    echo "=== ci-build: $$p ==="; \
	    $(MAKE) --no-print-directory PLATFORM=$$p CONFIG=unittest || exit 1; \
	done
	@echo ""
	@echo "=== ci-build complete ==="
	@find bin obj -type f \( -name 'urt_test*.bin' -o -name 'urt_test*.bc' -o -name 'urt_test*.o' \) 2>/dev/null | sort

# =======================================================================
# Clean
# =======================================================================

clean:
	rm -rf $(OBJDIR) $(TARGETDIR)

clean-all:
	rm -rf obj bin

BUILD_FLAGS := $(DFLAGS) $(BUILD_CMD_FLAGS) $(RAM_IMAGE) $(RAM_IMAGE_PACKER) $(URT_SOURCES)
FLAGS_CHANGED := $(shell printf '%s' '$(BUILD_FLAGS)' | cmp -s - $(FLAGSTAMP) || echo 1)

ifneq ($(FLAGS_CHANGED),)
.PHONY: flags_changed
flags_changed:
$(TARGET): flags_changed
endif

ifeq ($(PLATFORM),rp2040)
include platforms/rp2/boot2.mk
endif
