# Driver contract tests: each backend compiled on the host over its register model, running one suite.
# CI only: make -f Makefile -f test/driver/driver.mk driver-contract COMPILER=ldc
ifneq ($(filter freertos baremetal,$(OS)),)
    $(error driver contract tests require a host target)
endif
ifneq ($(COMPILER),ldc)
    $(error driver contract tests require COMPILER=ldc, for the platform section attributes)
endif

DRIVER_DIR := test/driver
DRIVER_BACKENDS := stm32f4 stm32f7 stm32h7 rp2040 rp2350 bl808_m0 bl808_d0 bl618 mt7621 bk7231 bk7258 bk7239n rtl8720

DRIVER_COMMON := $(DRIVER_DIR)/contract.d $(DRIVER_DIR)/model/cpu.d $(DRIVER_DIR)/model/line.d \
    $(DRIVER_DIR)/model/volatile.d $(DRIVER_DIR)/model/alloc.d src/object.d src/core/atomic.d src/urt/package.d

DRIVER_STM32 := $(DRIVER_DIR)/stm32/package.d $(DRIVER_DIR)/stm32/irq.d $(DRIVER_DIR)/stm32/fixture.d
driver_rtl8720 := $(VERSION_FLAG)AmebaD $(DRIVER_DIR)/ameba/irq.d $(DRIVER_DIR)/ameba/fixture.d

driver_stm32f4 := $(VERSION_FLAG)STM32 $(VERSION_FLAG)STM32F4 $(DRIVER_STM32)
driver_stm32f7 := $(VERSION_FLAG)STM32 $(VERSION_FLAG)STM32F7 $(DRIVER_STM32)
driver_stm32h7 := $(VERSION_FLAG)STM32 $(VERSION_FLAG)STM32H7 $(DRIVER_STM32)
driver_rp2040 = $(VERSION_FLAG)RP2040 $(DRIVER_RP)
driver_rp2350 = $(VERSION_FLAG)RP2350 $(DRIVER_RP)
DRIVER_RP := $(VERSION_FLAG)RP2 $(DRIVER_DIR)/rp2/package.d $(DRIVER_DIR)/rp2/irq.d $(DRIVER_DIR)/rp2/fixture.d
driver_bl808_m0 := $(VERSION_FLAG)Bouffalo $(VERSION_FLAG)BL808 $(VERSION_FLAG)BL808_M0 $(DRIVER_DIR)/bouffalo/mcu_irq.d $(DRIVER_DIR)/bouffalo/fixture.d
driver_bl808_d0 := $(VERSION_FLAG)Bouffalo $(VERSION_FLAG)BL808 $(VERSION_FLAG)BL808_D0 $(DRIVER_DIR)/bouffalo/d0_irq.d $(DRIVER_DIR)/bouffalo/fixture.d
driver_bl618 := $(VERSION_FLAG)Bouffalo $(VERSION_FLAG)BL618 $(DRIVER_DIR)/bouffalo/mcu_irq.d $(DRIVER_DIR)/bouffalo/fixture.d
driver_mt7621 := $(VERSION_FLAG)MT7621 $(DRIVER_DIR)/mt7621/package.d $(DRIVER_DIR)/mt7621/irq.d $(DRIVER_DIR)/mt7621/netcon.d $(DRIVER_DIR)/mt7621/fixture.d
driver_bk7231 := $(VERSION_FLAG)Beken $(VERSION_FLAG)BK7231 $(VERSION_FLAG)BK7231N $(DRIVER_DIR)/bk7231/alloc.d $(DRIVER_DIR)/bk7231/irq.d $(DRIVER_DIR)/bk7231/fixture.d
driver_bk7258 := $(VERSION_FLAG)BK7258 $(DRIVER_DIR)/bk7258/package.d $(DRIVER_DIR)/bk7258/irq.d $(DRIVER_DIR)/bk7258/fixture.d
driver_bk7239n := $(VERSION_FLAG)BK7239N $(driver_bk7258)

.PHONY: driver-contract
driver-contract:
	mkdir -p $(TARGETDIR)
	@set -e; for b in $(DRIVER_BACKENDS); do \
	    echo "=== driver contract: $$b ==="; \
	    case $$b in \
	        stm32f4)  flags='$(driver_stm32f4)' ;; \
	        stm32f7)  flags='$(driver_stm32f7)' ;; \
	        stm32h7)  flags='$(driver_stm32h7)' ;; \
	        rp2040)   flags='$(driver_rp2040)' ;; \
	        rp2350)   flags='$(driver_rp2350)' ;; \
	        rtl8720)  flags='$(driver_rtl8720)' ;; \
	        bl808_m0) flags='$(driver_bl808_m0)' ;; \
	        bl808_d0) flags='$(driver_bl808_d0)' ;; \
	        bl618)    flags='$(driver_bl618)' ;; \
	        mt7621)   flags='$(driver_mt7621)' ;; \
	        bk7231)   flags='$(driver_bk7231)' ;; \
	        bk7258)   flags='$(driver_bk7258)' ;; \
	        bk7239n)  flags='$(driver_bk7239n)' ;; \
	    esac; \
	    "$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $$flags $(DRIVER_COMMON) -of$(TARGETDIR)/contract-$$b$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/contract-$$b; \
	    ./$(TARGETDIR)/contract-$$b$(if $(filter windows,$(OS)),.exe); \
	done

# The BK7258 Wi-Fi driver over a model of the vendor's radio.
.PHONY: bk7258-wlan
driver-contract: bk7258-wlan
bk7258-wlan:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(VERSION_FLAG)BK7258 \
	    $(addprefix $(DRIVER_DIR)/bk7258/,package.d irq.d pbuf.d wlan.d) \
	    $(filter-out $(DRIVER_DIR)/contract.d,$(DRIVER_COMMON)) -of$(TARGETDIR)/bk7258-wlan$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/bk7258-wlan
	./$(TARGETDIR)/bk7258-wlan$(if $(filter windows,$(OS)),.exe)

# The BL618 and BL808 Bluetooth drivers over a model of their controller.
.PHONY: bl618-ble bl808-ble
driver-contract: bl618-ble bl808-ble
bl618-ble: BLE_MODEL = $(VERSION_FLAG)BL618 $(VERSION_FLAG)BL618Ble $(addprefix $(DRIVER_DIR)/bouffalo/,bl618_port.d bl618_probe.d bl618_rtos.d bl618_wifi.d)
bl808-ble: BLE_MODEL = $(VERSION_FLAG)BL808 $(VERSION_FLAG)BL808_M0 $(addprefix $(DRIVER_DIR)/bouffalo/,bl808_port.d bl808_wifi.d)
bl618-ble bl808-ble:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(VERSION_FLAG)Bouffalo $(BLE_MODEL) \
	    $(addprefix $(DRIVER_DIR)/bouffalo/,mcu_irq.d controller.d ble.d) \
	    $(filter-out $(DRIVER_DIR)/contract.d,$(DRIVER_COMMON)) -of$(TARGETDIR)/$@$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/$@
	./$(TARGETDIR)/$@$(if $(filter windows,$(OS)),.exe)

# The calls Realtek's WLAN driver makes to its operating system.
.PHONY: rtl8720-tasks
driver-contract: rtl8720-tasks
rtl8720-tasks:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(VERSION_FLAG)AmebaD \
	    $(addprefix $(DRIVER_DIR)/ameba/,irq.d radios.d ble.d heap.d tasks.d) \
	    $(filter-out $(DRIVER_DIR)/contract.d,$(DRIVER_COMMON)) -of$(TARGETDIR)/rtl8720-tasks$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/rtl8720-tasks
	./$(TARGETDIR)/rtl8720-tasks$(if $(filter windows,$(OS)),.exe)

# The IPQ4018 radio driver over a model of its radio.
.PHONY: ipq4018-radio
driver-contract: ipq4018-radio
ipq4018-radio:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(addprefix $(DRIVER_DIR)/,$(addprefix ipq4018/,alloc.d dma.d timer.d radio.d) model/line.d model/volatile.d) \
	    src/object.d src/core/atomic.d src/urt/package.d -of$(TARGETDIR)/ipq4018-radio -od$(OBJDIR)/ipq4018-radio
	./$(TARGETDIR)/ipq4018-radio

# The Qualcomm random source over a model of its generator.
.PHONY: ipq4018-trng ipq6010-trng
driver-contract: ipq4018-trng ipq6010-trng
ipq4018-trng ipq6010-trng: %-trng:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(VERSION_FLAG)$(subst ipq,IPQ,$*) $(addprefix $(DRIVER_DIR)/,qualcomm/trng.d model/volatile.d) \
	    src/object.d src/core/atomic.d src/urt/package.d -of$(TARGETDIR)/$@ -od$(OBJDIR)/$@
	./$(TARGETDIR)/$@

# Focused host check of the BK7238 two-bank PWM mux.
.PHONY: bk7238-pwm
bk7238-pwm:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(VERSION_FLAG)Beken $(VERSION_FLAG)BK7231 $(VERSION_FLAG)BK7238 $(VERSION_FLAG)BekenNative \
	    $(DRIVER_DIR)/bk7231/alloc.d $(DRIVER_DIR)/bk7231/irq.d $(DRIVER_DIR)/bk7231/pwm.d \
	    $(filter-out $(DRIVER_DIR)/contract.d,$(DRIVER_COMMON)) -of$(TARGETDIR)/bk7238-pwm$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/bk7238-pwm
	./$(TARGETDIR)/bk7238-pwm$(if $(filter windows,$(OS)),.exe)

# The RBL update receiver on each chip that has one.
OTA_BACKENDS := bk7231n bk7238 bk7239n
ota_bk7231n := $(VERSION_FLAG)Beken $(VERSION_FLAG)BK7231 $(VERSION_FLAG)BK7231N $(DRIVER_DIR)/bk7231/alloc.d $(DRIVER_DIR)/bk7231/irq.d
ota_bk7238 := $(VERSION_FLAG)Beken $(VERSION_FLAG)BK7231 $(VERSION_FLAG)BK7238 $(VERSION_FLAG)BekenNative $(DRIVER_DIR)/bk7231/alloc.d $(DRIVER_DIR)/bk7231/irq.d
ota_bk7239n := $(VERSION_FLAG)BK7239N $(VERSION_FLAG)BK7258 $(DRIVER_DIR)/bk7258/package.d $(DRIVER_DIR)/bk7258/irq.d

.PHONY: $(OTA_BACKENDS:%=ota-%)
driver-contract: $(OTA_BACKENDS:%=ota-%)
$(OTA_BACKENDS:%=ota-%): ota-%:
	mkdir -p $(TARGETDIR)
	"$(DC)" $(filter-out -unittest,$(DFLAGS)) -i $(ota_$*) $(DRIVER_DIR)/bk7231/ota.d $(DRIVER_DIR)/model/flash.d \
	    $(filter-out $(DRIVER_DIR)/contract.d,$(DRIVER_COMMON)) -of$(TARGETDIR)/$@$(if $(filter windows,$(OS)),.exe) -od$(OBJDIR)/$@
	./$(TARGETDIR)/$@$(if $(filter windows,$(OS)),.exe)
