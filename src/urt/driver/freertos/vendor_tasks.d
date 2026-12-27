/// Native task and queue handles for the Beken OS service boundary.
///
/// FreeRTOS cannot safely delete a queue under a blocked caller. The native
/// adapter rejects busy teardown and keeps the handle published. Stop IRQ
/// producers, wake waiters and release mutexes before retrying. The shared
/// bare-metal worker adapter instead cancels its own waiters on teardown.
/// Worker IDs expire at return or deletion. Never use one as a TCB address.
module urt.driver.freertos.vendor_tasks;

version (StockFreeRTOS):
version (BK7258Wlan):

import urt.internal.sys.freertos;
import urt.driver.irq : irq_critical;
import urt.mem.alloc : alloc, free;

nothrow @nogc:

struct Task;
struct Queue;
struct Semaphore;
struct Mutex
{
    private QueueHandle_t native;
    private Mutex* next;
}

private __gshared Mutex* mutexes;

bool in_interrupt()
{
    uint exception;
    asm nothrow @nogc { "mrs %0, ipsr" : "=r" (exception); }
    return exception != 0;
}

bool may_wait()
{
    uint mask;
    asm nothrow @nogc { "mrs %0, primask" : "=r" (mask); }
    return !mask && !in_interrupt();
}

// A vendor task handle is an opaque word. Native TCB addresses can be
// recycled immediately, so never expose them as long-lived SDK identities.
private struct Worker
{
    Worker* next;
    TaskHandle_t native;
    Task* token;
    TaskFunction_t entry;
}

private __gshared Worker* workers;
private __gshared size_t serial;

Task* task_create(TaskFunction_t entry, const(char)* name, uint bytes, void* arg,
                  uint priority, Task** output = null)
{
    if (!entry || !may_wait())
        return null;
    vTaskSuspendAll();
    scope(exit) xTaskResumeAll();
    if (output)
        *output = null;
    if (serial == size_t.max)
        return null;
    auto w = alloc!Worker();
    if (!w)
        return null;
    if (xTaskCreate(&run, name, bytes, arg, priority, &w.native) != pdPASS)
    {
        free(w);
        return null;
    }
    w.entry = entry;
    w.token = cast(Task*)++serial;
    vTaskSetThreadLocalStoragePointer(w.native, 0, w);
    auto guard = irq_critical();
    w.next = workers;
    workers = w;
    if (output)
        *output = w.token;
    return w.token;
}

private extern(C) void run(void* arg)
{
    auto w = cast(Worker*)pvTaskGetThreadLocalStoragePointer(null, 0);
    w.entry(arg);
    task_stop(null);
    assert(0);
}

Task* current_task()
{
    if (in_interrupt())
        return null;
    auto guard = irq_critical();
    const self = xTaskGetCurrentTaskHandle();
    for (auto w = workers; w; w = w.next)
        if (w.native == self)
            return w.token;
    return null;
}

bool task_stop(Task** slot)
{
    if (!may_wait())
        return false;
    Worker* w;
    const self = xTaskGetCurrentTaskHandle();
    {
        auto guard = irq_critical();
        auto link = &workers;
        while (*link && (slot ? (*link).token != *slot : (*link).native != self))
            link = &(*link).next;
        w = *link;
        if (!w)
            return false;
        for (auto op = active; op; op = op.next)
            if (op.owner == w.native)
                return false;
        // A completed take no longer has an Operation, but the kernel
        // still references the holder for priority inheritance. Only the
        // owner may give its locks. IRQ masking defers any waiter switch
        // until the registry walk and token retirement have completed.
        for (auto m = mutexes; m; m = m.next)
        {
            if (xQueueGetMutexHolder(m.native) != w.native)
                continue;
            if (w.native != self ||
                xQueueGenericSend(m.native, null, 0, queueSEND_TO_BACK) != pdPASS)
                return false;
        }
        if (slot)
            *slot = null;
        *link = w.next;
        // Prevent a retired task from running between unlink and deletion.
        if (w.native != self)
            vTaskSuspendAll();
    }
    auto native = w.native;
    vTaskSetThreadLocalStoragePointer(native, 0, null);
    free(w);
    if (native == self)
        vTaskDelete(null);
    else
    {
        vTaskDelete(native);
        xTaskResumeAll();
    }
    return true;
}

// FreeRTOS requires a queue to outlive every API call using it. A waiter
// may already be ready but still inside xQueueReceive. Refuse teardown
// until it returns. Never unpublish a busy slot or wake a replacement.
private __gshared Operation* active;

struct Operation
{
    @disable this(this);
    private Operation* next;
    private void* object;
    private TaskHandle_t owner;

    T* pin(T)(T** slot)
    {
        auto guard = irq_critical();
        if (!slot || !*slot)
            return null;
        object = *slot;
        owner = in_interrupt() ? null : xTaskGetCurrentTaskHandle();
        next = active;
        active = &this;
        return *slot;
    }

    ~this() nothrow @nogc
    {
        if (!object)
            return;
        auto guard = irq_critical();
        auto link = &active;
        while (*link != &this)
            link = &(*link).next;
        *link = next;
    }
}

bool retire(T)(T** slot)
{
    if (!may_wait() || !slot)
        return false;
    T* object;
    {
        auto guard = irq_critical();
        object = *slot;
        if (!object)
            return false;
        for (auto op = active; op; op = op.next)
            if (op.object == object)
                return false;
        static if (is(T == Mutex))
        {
            auto link = &mutexes;
            while (*link && *link != object)
                link = &(*link).next;
            if (!*link || xQueueGetMutexHolder(object.native))
                return false;
            *link = object.next;
        }
        *slot = null;
    }
    static if (is(T == Mutex))
    {
        vQueueDelete(object.native);
        free(object);
    }
    else
        vQueueDelete(object);
    return true;
}

bool in_task() => current_task() !is null;
void task_sleep(int ms) { vTaskDelay(ms > 0 ? cast(uint)ms : 0); }

private bool complete(int result, int woken)
{
    if (woken)
        urt_yield_from_isr();
    return result == pdPASS;
}

Queue* queue_create(uint width, uint count)
    => width && count ? cast(Queue*)xQueueGenericCreate(count, width, 0) : null;

void queue_delete(void* queue) { vQueueDelete(queue); }
bool queue_is_empty(Queue* queue) => xQueueIsQueueEmptyFromISR(queue) != 0;
bool queue_is_full(Queue* queue) => xQueueIsQueueFullFromISR(queue) != 0;

bool queue_write(Queue* queue, const(void)* message, int ms, bool isr, bool front = false)
{
    if (!isr)
        return xQueueGenericSend(queue, message, cast(uint)ms, front ? 1 : 0) == pdPASS;
    int woken;
    const result = xQueueGenericSendFromISR(queue, message, &woken, front ? 1 : 0);
    return complete(result, woken);
}

bool queue_read(Queue* queue, void* message, int ms, bool isr)
{
    if (!isr)
        return xQueueReceive(queue, message, cast(uint)ms) == pdPASS;
    int woken;
    const result = xQueueReceiveFromISR(queue, message, &woken);
    return complete(result, woken);
}

Semaphore* semaphore_create(int maximum)
    => maximum > 0 ? cast(Semaphore*)xQueueCreateCountingSemaphore(maximum, 0) : null;

bool semaphore_signal(Semaphore* sem)
{
    if (may_wait())
        return xQueueGenericSend(sem, null, 0, queueSEND_TO_BACK) == pdPASS;
    int woken;
    const result = xQueueGiveFromISR(sem, &woken);
    return complete(result, woken);
}

bool semaphore_wait(Semaphore* sem, int ms)
{
    if (may_wait())
        return xQueueSemaphoreTake(sem, cast(uint)ms) == pdPASS;
    int woken;
    const result = xQueueReceiveFromISR(sem, null, &woken);
    return complete(result, woken);
}

Mutex* mutex_create()
{
    if (!may_wait())
        return null;
    auto m = alloc!Mutex();
    if (!m)
        return null;
    m.native = xQueueCreateMutex(queueQUEUE_TYPE_MUTEX);
    if (!m.native)
    {
        free(m);
        return null;
    }
    auto guard = irq_critical();
    m.next = mutexes;
    mutexes = m;
    return m;
}

bool mutex_lock(Mutex* mutex)
    => mutex && may_wait() && xQueueSemaphoreTake(mutex.native, portMAX_DELAY) == pdPASS;
bool mutex_unlock(Mutex* mutex)
    => mutex && may_wait() &&
       xQueueGetMutexHolder(mutex.native) == xTaskGetCurrentTaskHandle() &&
       xQueueGenericSend(mutex.native, null, 0, queueSEND_TO_BACK) == pdPASS;

void notify_timer(Task* task)
{
    int woken;
    auto guard = irq_critical();
    auto w = workers;
    while (w && w.token != task)
        w = w.next;
    if (!w)
        return;
    vTaskNotifyGiveFromISR(w.native, &woken);
    if (woken)
        urt_yield_from_isr();
}

void wait_timer() { ulTaskNotifyTake(pdTRUE, portMAX_DELAY); }
