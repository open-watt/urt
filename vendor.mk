# Embedded C dependencies included through platforms.mk.

# Who runs a Wi-Fi radio's stations and access points: the chip vendor's code, or ours on the bare radio.
# A chip that offers only one of them needs no choice. The BL808's library can only be linked for one.
ifeq ($(PLATFORM),bl808)
  WIFI_MAC ?= vendor
endif
ifeq ($(WIFI_MAC),own)
  DFLAGS := $(DFLAGS) -d-version=WifiMacOwn
else ifeq ($(WIFI_MAC),vendor)
  DFLAGS := $(DFLAGS) -d-version=WifiMacVendor
else ifneq ($(WIFI_MAC),)
  $(error WIFI_MAC must be vendor or own)
endif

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
  DFLAGS := $(DFLAGS) $(addprefix -L,$(BL_WIFI_LIBS)) -L--wrap=assert_err -L--wrap=rxu_cntrl_frame_handle -L--wrap=mm_check_beacon \
      $(addprefix -L--wrap=,ipc_emb_dump rxl_cntrl_dump rxl_hwdesc_dump txl_cfm_dump txl_cntrl_env_dump txl_frame_dump)
  DFLAGS := $(DFLAGS) -L$(URT_ROOT)platforms/bl808_m0/vendor/ble/lib/libbtblecontroller_bl616_ble1m10s1bredr0.a
  # Replaced in ble_port.d, so that unused key exchange is not linked.
  DFLAGS := $(DFLAGS) $(addprefix -L--wrap=,ecc_init ecc_generate_key256 ecc_gen_new_public_key ecc_gen_new_secret_key llm_cmd_stat_send)
  BL_WPAN_LIB := $(OBJDIR)/bl_wpan/liblmac154.a
  BAREMETAL_LD_DEPS := $(BAREMETAL_LD_DEPS) $(BL_WPAN_LIB)
  DFLAGS := $(DFLAGS) -L$(BL_WPAN_LIB) -L--wrap=mm_hw_idle_evt -L--defsym=arch_memcpy=memcpy

  BL_STD_DIR  := $(URT_ROOT)platforms/bl808_m0/vendor/bl808_std
  BL_STD_INC  := $(BL_STD_DIR)/include
  BL_STD_SRCS := $(wildcard $(BL_STD_DIR)/src/*.c)
endif

endif

# Realtek's AmebaD station driver, from tools/fetch_ameba_sdk.sh or a full SDK checkout.
ifeq ($(PLATFORM),rtl8720)
  AMEBA_SDK_ROOT ?= $(URT_ROOT).ameba-sdk
  AMEBA_ASDK      := $(AMEBA_SDK_ROOT)/project/realtek_amebaD_va0_example/GCC-RELEASE/project_hp/asdk
  AMEBA_WLAN_LIBS := $(AMEBA_ASDK)/lib/application/lib_wlan.a $(AMEBA_ASDK)/lib/application/lib_wps.a
  # The fetch script turns the SDK's ROM symbol map into PROVIDEs, so uRT's definitions win.
  AMEBA_ROM_LD    := $(AMEBA_SDK_ROOT)/rom_symbols_provide.ld
  AMEBA_WLAN_SRC  := $(URT_SRCDIR)/urt/driver/ameba/rtl_stdio.c
  # Replaced by the stubs in wlan_glue.d, so that unused ciphers and statistics are not linked.
  AMEBA_WLAN_UNUSED := phydm_dm_summary omac1_aes_128 _bip_gcmp_protect \
      rtw_wep_encrypt rtw_wep_decrypt rtw_tkip_encrypt rtw_tkip_decrypt rtw_gcmp_encrypt rtw_gcmp_decrypt
  DFLAGS := $(DFLAGS) -J=$(AMEBA_SDK_ROOT) $(addprefix -L,$(AMEBA_WLAN_LIBS) $(AMEBA_ROM_LD)) \
      $(addprefix -L--wrap=,$(AMEBA_WLAN_UNUSED))
endif

# Beken's Wi-Fi 6 MAC and PHY libraries, and the sources they come with for the host side of them, from
# tools/fetch_beken_idk.sh or a full SDK checkout.
ifneq ($(filter bk7239n bk7258,$(PLATFORM)),)
  BK_IDK_ROOT ?= $(URT_ROOT).bk-idk/$(PLATFORM)
  BK_IDK_WIFI := components/bk_wifi
  BK_IDK_WPA  := components/wpa_supplicant-2.10
  BK_IDK_LWIP := components/lwip_intf_v2_1/lwip-2.1.2
  BK7258_WLAN_LIBS := $(addprefix $(BK_IDK_ROOT)/components/bk_libs/$(PLATFORM)/libs/,libwifi.a libbk_phy.a libbluetooth_controller_controller_only.a \
      $(if $(filter bk7239n,$(PLATFORM)),libbk_coex.a libproduct.a libmac802154.a))
  BK7258_WLAN_SRCS := \
      components/bk_bluetooth/soc/$(if $(filter bk7239n,$(PLATFORM)),bk7239n,bk7236)/bluetooth.c components/bk_bluetooth/feat_config/bt_feature_config.c \
      $(addprefix $(BK_IDK_WIFI)/src/,bk_wifi_adapter.c rw_ieee80211.c rw_msg_rx.c rw_msg_tx.c rw_task.c rwm_proto.c \
          rwnx_params.c rwnx_rx.c rwnx_td.c rwnx_tx.c rwnx_txq.c rwnx_utils.c skbuff.c) \
      $(addprefix components/bk_phy/src/,bk_phy_adapter.c bk_phy_api.c bk_rf_adapter.c) \
      components/bk_common/bk_feature.c middleware/boards/$(PLATFORM)/vnd_cal/vnd_cal.c $(addprefix middleware/soc/$(PLATFORM)/hal/,aon_pmu_hal.c sys_hal.c) \
      middleware/driver/pmu/aon_pmu_driver.c \
      $(addprefix middleware/driver/sys_ctrl/,sys_bt_driver.c sys_clock_driver.c sys_driver.c sys_driver_common.c sys_int_driver.c \
          sys_ps_driver.c sys_wifi_driver.c)
  BK7258_WLAN_INCS := components/bk_libs/$(PLATFORM)/config include include/os \
      $(addprefix $(BK_IDK_WIFI)/include,/ /bk_private /generated) \
      $(addprefix components/,bk_phy/include bk_common/include bk_rtos/include bk_system/include bk_pm/include \
          bk_event/include bk_netif/include bk_log/include bk_init/include bk_ps/include bk_coex/include \
          bk_bluetooth/include bk_bluetooth/include/private bk_cli bk_cli/include bk_cli/uart_debug temp_detect \
          temp_detect/include lwip_intf_v2_1/dhcpd) \
      $(addprefix middleware/soc/,$(PLATFORM) $(PLATFORM)/soc $(PLATFORM)/hal common/soc/include common/hal/include) \
      $(addprefix middleware/,arch/cm33/include boards/$(PLATFORM)/vnd_cal/include) \
      $(addprefix middleware/driver/,include include/bk_private include/bk_private/legacy $(PLATFORM) common gpio pmu \
          reset_reason saradc saradc/v1_2 spinlock sys_ctrl) \
      $(addprefix $(BK_IDK_LWIP)/,port src/include src/include/lwip) \
      $(addprefix $(BK_IDK_WPA)/,src/common bk_patch src/utils src src/drivers hostapd wpa_supplicant)
  DFLAGS := $(DFLAGS) $(if $(filter bk7239n,$(PLATFORM)),-J=$(BK_IDK_ROOT)/middleware/soc/bk7239n) $(addprefix -L,$(BK7258_WLAN_LIBS)) $(addprefix -L--wrap=,me_strategy_mem_init rxu_cntrl_frame_handle rwm_upload_data rwnx_start_xmit rwm_mgmt_tx_get_staidx fhost_txdesc_init) \
      $(if $(filter bk7239n,$(PLATFORM)),$(addprefix -L--wrap=,ble_request_rf_by_isr ble_release_rf_by_isr rf_module_vote_ctrl \
          rwnx_cal_set_rfconfig_WIFIPLL rwnx_cal_set_rfconfig_BTPLL))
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

ifdef BL_WPAN_LIB
# wpan.d replaces the weakened functions, which do not suit the BL808. Only a global symbol can be weakened.
$(OBJDIR)/bl_wpan/%.a: $(URT_ROOT)platforms/bl618/vendor/wpan/lib/%.a
	@mkdir -p $(OBJDIR)/bl_wpan
	$(BAREMETAL_GCC:-gcc=-objcopy) $(addprefix --globalize-symbol=,lmac154_recvInfo LMAC154_GET_MPDU LMAC154_SET_MPDU) $< $@.global
	$(BAREMETAL_GCC:-gcc=-objcopy) $(addprefix --weaken-symbol=,LMAC154_GET_MPDU LMAC154_SET_MPDU lmac154_writeTxAckFrame) $@.global $@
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

ifdef BK7258_WLAN_SRCS
  BK7258_WLAN_OBJS = $(addprefix $(OBJDIR)/bk7258_wlan/,vendor_stdio.o wlan_shim.o ble_shim.o) $(BK7258_WLAN_SRCS:%.c=$(OBJDIR)/bk7258_wlan/%.o)
  BK7258_WLAN_CFLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -ffreestanding -Os -ffunction-sections -fdata-sections
  # The vendor's code does not compile cleanly under -Wall, and neither do its headers.
  BK7258_WLAN_VENDOR := -std=gnu17 -w -include $(URT_SRCDIR)/urt/driver/bk7258/vendor_config.h -I$(URT_SRCDIR)/urt/driver/bk7258/generated $(addprefix -I$(BK_IDK_ROOT)/,$(BK7258_WLAN_INCS))
$(OBJDIR)/bk7258_wlan/%.o: $(URT_SRCDIR)/urt/driver/bk7258/%.c $(BK_IDK_ROOT)/$(firstword $(BK7258_WLAN_SRCS))
	@mkdir -p $(dir $@)
	$(BAREMETAL_GCC) $(BK7258_WLAN_CFLAGS) $(if $(filter %_shim.o,$(@F)),$(BK7258_WLAN_VENDOR)) -c -o $@ $<
$(OBJDIR)/bk7258_wlan/%.o: $(BK_IDK_ROOT)/%.c $(URT_SRCDIR)/urt/driver/bk7258/vendor_config.h
	@mkdir -p $(dir $@)
	$(BAREMETAL_GCC) $(BK7258_WLAN_CFLAGS) $(BK7258_WLAN_VENDOR) -c -o $@ $<
$(BK_IDK_ROOT)/%.c:
	@echo "missing $@: run tools/fetch_beken_idk.sh $(BK_IDK_ROOT) $(PLATFORM)" >&2; exit 1
endif

ifdef MBEDTLS_LIB
$(OBJDIR)/mbedtls/%.o: $(dir $(MBEDTLS_SHIM_SRC))%.c
	@mkdir -p $(OBJDIR)/mbedtls
	$(BAREMETAL_GCC) $(MBEDTLS_CFLAGS) -c -o $@ $<
endif

# Single aggregate for consumers to link; the per-blob lists above are private.
VENDOR_OBJS = $(TLSF_OBJS) $(BL_WIFI_OBJS) $(BL_STD_OBJS) $(MBEDTLS_OBJS) $(AMEBA_WLAN_OBJS) $(BK7258_WLAN_OBJS)
