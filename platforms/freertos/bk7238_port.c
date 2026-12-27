#include "FreeRTOS.h"
#include "task.h"

extern void vPortStartFirstTask(void);
extern void bk_start_tick(void);
extern void intc_irq(uint32_t pc);
volatile uint32_t ulCriticalNesting = 1;
static volatile BaseType_t pending;

void vPortEnterCritical(void)
{
    portDISABLE_INTERRUPTS();
    ++ulCriticalNesting;
}

void vPortExitCritical(void)
{
    if (ulCriticalNesting && !--ulCriticalNesting)
        portENABLE_INTERRUPTS();
}

static void returned(void)
{
    vTaskDelete(NULL);
    for (;;) {}
}

StackType_t *pxPortInitialiseStack(StackType_t *top, TaskFunction_t code, void *arg)
{
    // portasm.s restores nesting, SPSR, user r0-r14 and IRQ return PC.
    StackType_t *frame = top - 18;
    frame[0] = 0;
    frame[1] = 0x1f | (((uintptr_t)code & 1u) << 5);
    frame[2] = (uintptr_t)arg;
    for (int i = 3; i < 15; ++i)
        frame[i] = 0;
    frame[15] = (uintptr_t)top;
    frame[16] = (uintptr_t)returned;
    frame[17] = ((uintptr_t)code & ~1u) + 4;
    return frame;
}

BaseType_t xPortStartScheduler(void)
{
    bk_start_tick();
    vPortStartFirstTask();
    return pdFAIL;
}

void vPortEndScheduler(void) { portDISABLE_INTERRUPTS(); }
void bk_request_switch(void) { pending = pdTRUE; }

void bk_tick(void)
{
    if (xTaskIncrementTick())
        bk_request_switch();
}

void bk_dispatch_irq(uint32_t pc)
{
    intc_irq(pc);
    if (pending)
    {
        pending = pdFALSE;
        vTaskSwitchContext();
    }
}
