#pragma once
#include <stdint.h>
uint32_t portDISABLE_IRQ(void);
uint32_t portDISABLE_FIQ(void);
void portENABLE_IRQ(void);
void portENABLE_FIQ(void);
uint32_t platform_is_in_interrupt_context(void);
