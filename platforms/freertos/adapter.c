#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include "FreeRTOS.h"
#include "task.h"

extern unsigned char _tls_base[], _tdata_load[], _tdata_start[], _tdata_end[];
#ifdef __riscv
#define TLS_BASE _tdata_start
#else
#define TLS_BASE _tls_base
void *urt_thread_pointer = _tls_base;
#endif

void urt_init_tls(UrtTLS *block)
{
    memset(block, 0, sizeof(*block));
    if (&_tdata_end[0] != &_tdata_start[0])
        memcpy((unsigned char *)URT_TLS_PTR(block) + ((uintptr_t)_tdata_start - (uintptr_t)TLS_BASE),
               _tdata_load, (uintptr_t)_tdata_end - (uintptr_t)_tdata_start);
}

int *urt_errno_location(void) { return &errno; }

// Kernel objects share the locked uRT TLSF pool.
void *pvPortMalloc(size_t size) { return malloc(size); }
void vPortFree(void *ptr) { free(ptr); }

_Static_assert(sizeof(TickType_t) == 4 && sizeof(BaseType_t) == 4, "uRT ABI");
_Static_assert(configTASK_NOTIFICATION_ARRAY_ENTRIES >= 2, "reactor and fibre need separate slots");

BaseType_t urt_task_create(TaskFunction_t entry, const char *name, uint32_t bytes,
                           void *context, UBaseType_t priority, TaskHandle_t *handle)
{
    if (!bytes || priority >= configMAX_PRIORITIES)
        return pdFAIL;
    size_t words = 1 + (bytes - 1) / sizeof(StackType_t);
    if (words > SIZE_MAX / sizeof(StackType_t) || words < configMINIMAL_STACK_SIZE)
        return pdFAIL;
    return xTaskCreate(entry, name ? name : "urt", words, context, priority, handle);
}

#ifdef __riscv
// The RISC-V dispatcher runs with interrupts masked. Change contexts only
// after all callbacks have returned, once per trap.
static BaseType_t switch_pending;
extern void _irq_dispatch(unsigned);
void urt_yield_from_isr(void) { switch_pending = pdTRUE; }
void urt_kernel_tick(void)
{
    if (xTaskIncrementTick())
        switch_pending = pdTRUE;
}
void freertos_risc_v_application_interrupt_handler(uint32_t cause)
{
    _irq_dispatch(cause & 0x7fffffff);
    if (switch_pending)
    {
        switch_pending = pdFALSE;
        vTaskSwitchContext();
    }
}
// Startup selects machine ECALL via the CLIC cause or PFIC vector 5.
void freertos_risc_v_application_exception_handler(void)
{
    vTaskSwitchContext();
}
#else
void urt_yield_from_isr(void)
{
    portYIELD_FROM_ISR(pdTRUE);
}

#endif

static void halt(void)
{
    taskDISABLE_INTERRUPTS();
    for (;;) __asm volatile ("wfi");
}

void vApplicationStackOverflowHook(TaskHandle_t task, char *name)
{
    halt();
}

extern int main(int, char **);
static void run_application(void *arg)
{
    main(0, NULL);
    halt();
}

void urt_start_scheduler(void)
{
    if (urt_task_create(run_application, "openwatt", 16384, NULL, 3, NULL) == pdPASS)
        vTaskStartScheduler();
    halt();
}
