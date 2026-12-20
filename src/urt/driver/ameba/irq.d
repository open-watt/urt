module urt.driver.ameba.irq;

public import urt.driver.cortex_m.nvic;

enum bool has_per_irq_control = true;
enum bool has_irq_priority = true;
enum bool has_wait_for_interrupt = true;
enum bool has_global_irq_state = true;
enum bool has_smp = false;
enum uint irq_max = 64;
