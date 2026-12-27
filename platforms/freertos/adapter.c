#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include "FreeRTOS.h"
#include "task.h"

extern unsigned char _tls_base[], _tdata_load[], _tdata_start[], _tdata_end[];
void *urt_thread_pointer = _tls_base;

void urt_init_tls(UrtTLS *block)
{
    memset(block, 0, sizeof(*block));
    if (&_tdata_end[0] != &_tdata_start[0])
        memcpy((unsigned char *)URT_TLS_PTR(block) + ((uintptr_t)_tdata_start - (uintptr_t)_tls_base),
               _tdata_load, (uintptr_t)_tdata_end - (uintptr_t)_tdata_start);
}

int *urt_errno_location(void) { return &errno; }

#ifndef BK7238
// Kernel objects share the locked uRT TLSF pool.
void *pvPortMalloc(size_t size) { return malloc(size); }
void vPortFree(void *ptr) { free(ptr); }
#endif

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

void urt_yield_from_isr(void)
{
#ifdef BK7238
    extern void bk_request_switch(void);
    bk_request_switch();
#else
    portYIELD_FROM_ISR(pdTRUE);
#endif
}

static void halt(void)
{
    taskDISABLE_INTERRUPTS();
#ifdef BK7238
    for (;;) portNOP();
#else
    for (;;) __asm volatile ("wfi");
#endif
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
