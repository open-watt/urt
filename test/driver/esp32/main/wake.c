#include <stdatomic.h>
#include <stdio.h>
#include <stdbool.h>
#include <stdlib.h>
#include "esp_err.h"
#include "esp_attr.h"
#include "esp_freertos_hooks.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

extern void handoff_to(TaskHandle_t task);
static TaskHandle_t owner;
static atomic_bool armed, delivered, released;

static void IRAM_ATTR wake_from_tick(void)
{
    if (atomic_load(&armed)) {
        atomic_store(&armed, false);
        BaseType_t woken = pdFALSE;
        vTaskNotifyGiveFromISR(owner, &woken);
        atomic_store(&delivered, true);
    }
}

static void peer(void *arg)
{
    while (eTaskGetState(owner) != eBlocked)
        vTaskDelay(1);

    // Consume the incoming handoff before returning through the same driver.
    if (ulTaskNotifyTakeIndexed(1, pdTRUE, 0) + ulTaskNotifyTake(pdTRUE, 0) != 1)
        abort();
    atomic_store(&armed, true);
    while (!atomic_load(&delivered))
        vTaskDelay(1);
    esp_deregister_freertos_tick_hook_for_cpu(wake_from_tick, 0);

    // The ISR ran while the owner was waiting for our explicit return.
    if (eTaskGetState(owner) != eBlocked) {
        puts("FAIL ISR unblocked owner");
        abort();
    }
    atomic_store(&released, true);
    handoff_to(owner);
    abort();
}

void app_main(void)
{
    owner = xTaskGetCurrentTaskHandle();
    ESP_ERROR_CHECK(esp_register_freertos_tick_hook_for_cpu(wake_from_tick, 0));
    TaskHandle_t task;
    if (xTaskCreate(peer, "peer", 4096, NULL, uxTaskPriorityGet(NULL), &task) != pdPASS)
        abort();
    handoff_to(task);
    if (!atomic_load(&released)) {
        puts("FAIL owner returned before peer release");
        abort();
    }
    if (ulTaskNotifyTake(pdTRUE, 0) != 1 || ulTaskNotifyTake(pdTRUE, 0) != 0)
        abort();
    puts("PASS owner blocked through tick ISR, explicit return, one application wake");
}
