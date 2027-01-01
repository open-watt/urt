# Embedded C dependencies included through platforms.mk.

ifeq ($(OS),baremetal)
TLSF_DIR  := $(URT_ROOT)third_party/tlsf
TLSF_SRCS := $(TLSF_DIR)/tlsf.c
endif

ifneq ($(filter bl808 bl808_d0 bl618,$(PLATFORM)),)

# rv32 cores (BL618 + BL808 M0) share the BL618 .a; rv64 D0 uses its own. Key
# on ARCH so a defaulted PROCESSOR can't pick the wrong-width archive.
ifeq ($(USE_MBEDTLS),1)
  MBEDTLS_INC := $(URT_ROOT)third_party/mbedtls/include
  ifeq ($(ARCH),riscv)
    MBEDTLS_LIB := $(URT_ROOT)platforms/bl618/lib/libmbedtls.a
  else
    MBEDTLS_LIB := $(URT_ROOT)platforms/bl808_d0/lib/libmbedtls.a
  endif
  DFLAGS := $(DFLAGS) -L$(MBEDTLS_LIB)
endif

ifeq ($(PLATFORM),bl808)
  BL_WIFI_DIR  := $(URT_ROOT)platforms/bl808_m0/vendor/wifi
  BL_WIFI_INC  := $(BL_WIFI_DIR)/include
  BL_WIFI_SRCS := $(wildcard $(BL_WIFI_DIR)/src/*.c)
  BL_WIFI_LIBS := $(BL_WIFI_DIR)/lib/libwifi.a $(BL_WIFI_DIR)/lib/libbl606p_phyrf.a
  DFLAGS := $(DFLAGS) $(addprefix -L,$(BL_WIFI_LIBS)) -L--wrap=assert_err -L--wrap=rxu_cntrl_frame_handle -L--wrap=mm_check_beacon
  DFLAGS := $(DFLAGS) -d-version=BL808Wpan -L$(URT_ROOT)platforms/bl808_m0/vendor/wpan/lib/liblmac154.a -L--wrap=mm_hw_idle_evt -L--defsym=arch_memcpy=memcpy
  ifdef BL808_BLE_LIB
    DFLAGS := $(DFLAGS) -d-version=BL808Ble -L$(BL808_BLE_LIB)
  endif

  BL_STD_DIR  := $(URT_ROOT)platforms/bl808_m0/vendor/bl808_std
  BL_STD_INC  := $(BL_STD_DIR)/include
  BL_STD_SRCS := $(wildcard $(BL_STD_DIR)/src/*.c)
endif

endif

# Realtek's AmebaD station driver, from tools/fetch_ameba_sdk.sh or a full SDK checkout.
ifeq ($(PLATFORM)$(AMEBA_WLAN),rtl87201)
  AMEBA_SDK_ROOT ?= $(URT_ROOT).ameba-sdk
  AMEBA_ASDK      := $(AMEBA_SDK_ROOT)/project/realtek_amebaD_va0_example/GCC-RELEASE/project_hp/asdk
  AMEBA_WLAN_LIBS := $(AMEBA_ASDK)/lib/application/lib_wlan.a $(AMEBA_ASDK)/lib/application/lib_wps.a
  # The fetch script turns the SDK's ROM symbol map into PROVIDEs, so uRT's definitions win.
  AMEBA_ROM_LD    := $(AMEBA_SDK_ROOT)/rom_symbols_provide.ld
  AMEBA_WLAN_SRC  := $(URT_SRCDIR)/urt/driver/ameba/rtl_stdio.c
  # Replaced by the stubs in wlan_glue.d, so that unused ciphers and statistics are not linked.
  AMEBA_WLAN_UNUSED := phydm_dm_summary omac1_aes_128 _bip_gcmp_protect \
      rtw_wep_encrypt rtw_wep_decrypt rtw_tkip_encrypt rtw_tkip_decrypt rtw_gcmp_encrypt rtw_gcmp_decrypt
  DFLAGS := $(DFLAGS) -d-version=AmebaWlan -J=$(AMEBA_SDK_ROOT) $(addprefix -L,$(AMEBA_WLAN_LIBS) $(AMEBA_ROM_LD)) \
      $(addprefix -L--undefined=,rltk_wlan_init rltk_wlan_start rltk_wlan_deinit rltk_wlan_control) \
      $(addprefix -L--wrap=,$(AMEBA_WLAN_UNUSED)) -L--defsym=DiagPrintf=_rtl_printf
endif

# BAREMETAL_SPECS routes a bare cross-gcc to picolibc's hosted headers.
ifdef TLSF_DIR
  ifneq ($(PLATFORM),bl808_d0)
    TLSF_DEFINES += -DTLSF_ALIGN_SIZE_LOG2=3
  endif
  TLSF_OBJS    = $(patsubst $(TLSF_DIR)/%.c,$(OBJDIR)/tlsf/%.o,$(TLSF_SRCS))
  TLSF_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os \
      -ffunction-sections -fdata-sections -DNDEBUG -fcommon $(TLSF_DEFINES) \
      -include $(TLSF_DIR)/tlsf_silent.h
endif

ifdef BL_WIFI_DIR
  BL_WIFI_OBJS    = $(patsubst $(BL_WIFI_DIR)/src/%.c,$(OBJDIR)/bl_wifi/%.o,$(BL_WIFI_SRCS))
  # -fshort-enums: libwifi.a uses packed enums; lmac_msg's header is 8 bytes
  # only with it -- otherwise the blob reads dest/src at the wrong offsets.
  BL_WIFI_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os \
      -I$(BL_WIFI_INC) -I$(BL_WIFI_INC)/bl_os_adapter \
      -DCFG_CHIP_BL808 -DCFG_TXDESC=4 -DCFG_STA_MAX=5 \
      -fcommon -fshort-enums
endif

ifdef BL_STD_DIR
  BL_STD_OBJS    = $(patsubst $(BL_STD_DIR)/src/%.c,$(OBJDIR)/bl_std/%.o,$(BL_STD_SRCS))
  BL_STD_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os \
      -I$(BL_STD_INC) -DBL808 -DARCH_RISCV -fcommon
endif

ifdef MBEDTLS_LIB
  MBEDTLS_SHIM_SRC := $(URT_SRCDIR)/urt/internal/mbedtls.c
  MBEDTLS_OBJS      = $(OBJDIR)/mbedtls/$(notdir $(MBEDTLS_SHIM_SRC:.c=.o))
  MBEDTLS_CFLAGS   := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Oz \
      -ffunction-sections -fdata-sections \
      -I$(MBEDTLS_INC) -DMBEDTLS_CONFIG_FILE='"mbedtls_config_openwatt.h"' -fcommon
endif

ifdef TLSF_DIR
$(OBJDIR)/tlsf/%.o: $(TLSF_DIR)/%.c $(TLSF_DIR)/tlsf.h $(TLSF_DIR)/tlsf_silent.h \
    $(URT_ROOT)platforms.mk $(URT_ROOT)vendor.mk
	@mkdir -p $(OBJDIR)/tlsf
	$(BAREMETAL_GCC) $(TLSF_CFLAGS) -c -o $@ $<
endif

ifdef BL_WIFI_DIR
$(OBJDIR)/bl_wifi/%.o: $(BL_WIFI_DIR)/src/%.c
	@mkdir -p $(OBJDIR)/bl_wifi
	$(BAREMETAL_GCC) $(BL_WIFI_CFLAGS) -c -o $@ $<
endif

ifdef BL_STD_DIR
$(OBJDIR)/bl_std/%.o: $(BL_STD_DIR)/src/%.c
	@mkdir -p $(OBJDIR)/bl_std
	$(BAREMETAL_GCC) $(BL_STD_CFLAGS) -c -o $@ $<
endif

ifdef AMEBA_WLAN_SRC
  AMEBA_WLAN_OBJS = $(OBJDIR)/ameba_wlan/rtl_stdio.o
  AMEBA_WLAN_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os \
      -ffunction-sections -fdata-sections
$(OBJDIR)/ameba_wlan/%.o: $(dir $(AMEBA_WLAN_SRC))%.c
	@for f in $(AMEBA_ROM_LD) $(AMEBA_WLAN_LIBS); do test -f $$f || { echo "missing $$f: run tools/fetch_ameba_sdk.sh $(AMEBA_SDK_ROOT)" >&2; exit 1; }; done
	@mkdir -p $(OBJDIR)/ameba_wlan
	$(BAREMETAL_GCC) $(AMEBA_WLAN_CFLAGS) -c -o $@ $<
endif

ifdef MBEDTLS_LIB
$(OBJDIR)/mbedtls/%.o: $(dir $(MBEDTLS_SHIM_SRC))%.c
	@mkdir -p $(OBJDIR)/mbedtls
	$(BAREMETAL_GCC) $(MBEDTLS_CFLAGS) -c -o $@ $<
endif

# Single aggregate for consumers to link; the per-blob lists above are private.
VENDOR_OBJS = $(TLSF_OBJS) $(BL_WIFI_OBJS) $(BL_STD_OBJS) $(MBEDTLS_OBJS) $(AMEBA_WLAN_OBJS)
