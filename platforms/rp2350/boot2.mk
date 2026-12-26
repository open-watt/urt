# Seal the position-independent second stage before linking so ELF, BIN and UF2 agree.
BOOT2_CRC := $(dir $(lastword $(MAKEFILE_LIST)))boot2_crc.py
$(OBJDIR)/start.o: $(BAREMETAL_DIR)/start.S $(BOOT2_CRC)
	@mkdir -p $(OBJDIR)
	$(BAREMETAL_GCC) $(BAREMETAL_CFLAGS) -c -o $@.tmp $<
	arm-none-eabi-objcopy -O binary -j .boot2 $@.tmp $(OBJDIR)/boot2.bin
	python3 $(BOOT2_CRC) $(OBJDIR)/boot2.bin
	arm-none-eabi-objcopy --update-section .boot2=$(OBJDIR)/boot2.bin $@.tmp $@
