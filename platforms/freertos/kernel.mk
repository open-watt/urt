RTOS_TLS_BYTES := 4352
DFLAGS := $(DFLAGS) -L--defsym=__urt_task_tls_capacity=$(RTOS_TLS_BYTES)
rtos_default_goal := $(.DEFAULT_GOAL)
ifndef FREERTOS_KERNEL
    FREERTOS_KERNEL := $(URT_ROOT)obj/FreeRTOS-Kernel-11.2.0
    RTOS_STAMP := $(FREERTOS_KERNEL)/.verified
endif
RTOS_CONFIG := $(URT_ROOT)platforms/freertos
RTOS_PORT := $(FREERTOS_KERNEL)/portable/GCC/$(RTOS_PORT_NAME)
RTOS_NAMES := tasks queue list event_groups port portasm adapter
ifeq ($(RTOS_PORT_NAME),ARM_CM7/r0p1)
# Cortex-M7 includes PendSV and SVC in port.c.
RTOS_NAMES := $(filter-out portasm,$(RTOS_NAMES))
endif
RTOS_OBJS := $(addprefix $(OBJDIR)/freertos/,$(addsuffix .o,$(RTOS_NAMES)))
VENDOR_OBJS += $(RTOS_OBJS)
ifeq ($(BK7258_WLAN),1)
RTOS_DEFINES += -DURT_VENDOR_TASKS
endif
RTOS_FLAGS := $(BAREMETAL_CFLAGS) $(BAREMETAL_SPECS) -Os -ffreestanding -ffunction-sections -fdata-sections \
    -DURT_TLS_BYTES=$(RTOS_TLS_BYTES) -DURT_CPU_HZ=$(RTOS_CPU_HZ) $(RTOS_DEFINES) -I$(RTOS_CONFIG) -I$(FREERTOS_KERNEL)/include -I$(RTOS_PORT)

ifdef RTOS_STAMP
$(RTOS_STAMP):
	python3 $(URT_ROOT)tools/fetch_freertos.py "$(FREERTOS_KERNEL)"

# Make must know the downloaded sources exist before resolving the pattern rules.
$(addprefix $(FREERTOS_KERNEL)/,tasks.c queue.c list.c event_groups.c) $(RTOS_PORT)/port.c $(RTOS_PORT)/portasm.c: | $(RTOS_STAMP) ;
$(RTOS_OBJS): | $(RTOS_STAMP)
endif

define kernel_source
$(OBJDIR)/freertos/%.o: $(1)/%.c $(RTOS_CONFIG)/FreeRTOSConfig.h $(RTOS_CONFIG)/kernel.mk
	@mkdir -p $$(@D)
	$$(BAREMETAL_GCC) $$(RTOS_FLAGS) -MMD -MP -c $$< -o $$@
endef
$(foreach dir,$(RTOS_CONFIG) $(RTOS_PORT) $(FREERTOS_KERNEL),$(eval $(call kernel_source,$(dir))))

# A change in vendor support changes the TCB layout. Keep all translation
# units in sync even when reusing the same build directory.
RTOS_FLAGS_FILE := $(OBJDIR)/freertos/build.flags
.PHONY: force_kernel_flags
$(RTOS_FLAGS_FILE): export URT_KERNEL_FLAGS := $(BAREMETAL_GCC) $(RTOS_FLAGS)
$(RTOS_FLAGS_FILE): force_kernel_flags
	@mkdir -p $(@D)
	@printf '%s\n' "$$URT_KERNEL_FLAGS" > "$@.tmp" && \
	    if cmp -s "$@.tmp" "$@"; then rm -f "$@.tmp"; else mv -f "$@.tmp" "$@"; fi

$(RTOS_OBJS): $(RTOS_FLAGS_FILE)
-include $(RTOS_OBJS:.o=.d)
.DEFAULT_GOAL := $(rtos_default_goal)
