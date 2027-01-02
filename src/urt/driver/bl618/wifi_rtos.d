module urt.driver.bl618.wifi_rtos;

version (BL618):

import urt.driver.baremetal.heap : free_c = free, malloc;
import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.driver.bl618.wifi : wifi_changing;
import urt.driver.vendor_tasks;
import urt.mem.alloc : alloc, free;
import urt.system : get_sysinfo;
import urt.time : getTime, MonoTime;

nothrow @nogc:

enum Radio : ubyte
{
    wifi,
    ble,
    wpan,
}

/// Sets what asks for a call of a radio's service. Each radio's service runs the tasks of all three.
void set_wake(Radio radio, void function() nothrow @nogc callback)
{
    wakes[radio] = callback;
    wake_all();
}

void wake(Radio radio)
{
    if (wakes[radio])
        wakes[radio]();
}

void wake_all()
{
    foreach (callback; wakes)
        if (callback)
            callback();
}

/// Has the tasks run again, whichever radio is open. Called for anything that a task may be waiting for.
void wake_tasks()
{
    foreach (callback; wakes)
        if (callback)
            return callback();
}

/// Returns whether any task ran, in which case another may now be ready.
bool service_radio_tasks()
{
    version (BL618WifiTrace)
    {
        import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_restore;
        trace_enter = (ubyte id) => trace_checkpoint(cast(ushort)(0x100 | id));
        trace_exit = &trace_restore;
    }
    const changing = wifi_changing();
    ran = service_tasks();
    if (changing && !wifi_changing())
        wake(Radio.wpan);
    return ran;
}

/// When the tasks next need to run unless something wakes them first, or MonoTime.init if they do not.
MonoTime radio_tasks_deadline()
{
    const next = ran ? 0 : next_task_deadline();
    return next == ulong.max ? MonoTime.init : next ? MonoTime(next) : getTime();
}

MonoTime earliest(MonoTime a, MonoTime b)
    => !a || (b && b < a) ? b : a;


extern(C)
{
    int rtos_init() => 0;
    uint rtos_now(bool isr) => cast(uint)(mtime_read() / (mtime_freq_hz / 1000));
    void* rtos_malloc(uint bytes) => malloc(bytes);
    void rtos_free(void* memory) { free_c(memory); }

    void rtos_heap_info(int* total, int* remaining, int* largest)
    {
        const pool = get_sysinfo().pools[0];
        *total = cast(int)pool.total;
        *remaining = cast(int)(pool.total - pool.used);
        *largest = cast(int)pool.largest_free;
    }

    int rtos_task_create(TaskEntry entry, const(char)* name, int task_id, ushort stack_words,
                         void* context, uint priority, Task** out_task)
    {
        auto task = task_create(entry, name, size_t(stack_words) * uint.sizeof, context, priority, cast(ubyte)task_id);
        if (out_task)
            *out_task = task;
        wake_tasks();
        return task is null;
    }

    void rtos_task_delete(Task* task)
    {
        task_stop(task);
    }

    Task* rtos_get_task_handle() => current_task();

    Task* xTaskGetHandle(const(char)* name) => find_task(name);

    void rtos_task_suspend(int milliseconds)
    {
        if (milliseconds > 0)
            task_sleep(milliseconds);
    }

    int rtos_task_init_notification(Task* task) => 0;

    int rtos_task_wait_notification(int timeout) => cast(int)task_take_notifications(timeout);

    void rtos_task_notify(Task* task, bool isr)
    {
        task_notify(task);
        wake_tasks();
    }

    int rtos_queue_create(int width, int capacity, Queue** out_queue)
    {
        *out_queue = width > 0 && capacity > 0 ? queue_create(width, capacity) : null;
        return *out_queue ? 0 : -1;
    }

    void rtos_queue_delete(Queue* queue)
    {
        queue_delete(queue);
    }

    bool rtos_queue_is_empty(Queue* queue) => queue_is_empty(queue);

    int rtos_queue_write(Queue* queue, const(void)* message, int timeout, bool isr)
    {
        if (!queue_write(queue, message, timeout, isr))
            return 1;
        wake_tasks();
        return 0;
    }

    int rtos_queue_read(Queue* queue, void* message, int timeout, bool isr)
        => !queue_read(queue, message, timeout, isr);

    int rtos_semaphore_create(Semaphore** out_sem, int maximum, int initial)
    {
        *out_sem = null;
        if (maximum <= 0 || initial < 0 || initial > maximum)
            return -1;
        *out_sem = alloc!Semaphore(Semaphore(maximum, initial));
        return *out_sem ? 0 : -1;
    }

    void rtos_semaphore_delete(Semaphore* sem) { free(sem); }

    int rtos_semaphore_signal(Semaphore* sem, bool isr)
    {
        if (!semaphore_signal(sem))
            return 1;
        wake_tasks();
        return 0;
    }

    int rtos_semaphore_wait(Semaphore* sem, int timeout) => !semaphore_wait(sem, timeout);

    int rtos_mutex_create(Mutex** out_mutex)
    {
        *out_mutex = alloc!Mutex();
        return *out_mutex ? 0 : -1;
    }

    void rtos_mutex_delete(Mutex* mutex)
    {
        assert(!mutex.owner);
        free(mutex);
    }

    void rtos_mutex_lock(Mutex* mutex)
    {
        const acquired = mutex_lock(mutex);
        assert(acquired);
    }

    void rtos_mutex_unlock(Mutex* mutex)
    {
        mutex_unlock(mutex);
    }

    Task* rtos_mutex_get_holder(Mutex* mutex) => mutex.owner;

    // The supplicant waits on multiple local control queues in one fibre.
    int bl618_wait(int timeout, int function(void*) nothrow @nogc ready, void* context)
    {
        return wait_for(timeout, () => ready(context) != 0);
    }
}


private:

__gshared void function() nothrow @nogc[Radio.max + 1] wakes;
__gshared bool ran;

version (BL618Ble)
{
    extern(C) extern __gshared Queue* xRwmainQueue;

    // Caller keeps interrupts masked through the post, so an ISR cannot
    // consume the last slot between this check and the controller enqueue.
    package bool controller_queue_ready()
        => xRwmainQueue && xRwmainQueue.ring.available() >= xRwmainQueue.width;
}

version (BL618Ble) extern(C)
{
    // The controller uses FreeRTOS success values and passes capacity before item size.
    int btblecontroller_task_new(TaskEntry entry, const(char)* name, int words, void* arg, int priority, Task** handle)
    {
        if (words <= 0 || words > ushort.max)
            return 0;
        return rtos_task_create(entry, name, 0, cast(ushort)words, arg, priority, handle) == 0;
    }
    void btblecontroller_task_delete(Task* task) { rtos_task_delete(task); }
    void btblecontroller_TaskDelay(uint ms) { rtos_task_suspend(cast(int)ms); }
    Queue* btblecontroller_queue_new(uint count, uint width)
    {
        Queue* queue;
        return rtos_queue_create(width, count, &queue) == 0 ? queue : null;
    }
    void btblecontroller_queue_free(Queue* queue) { rtos_queue_delete(queue); }
    // On-chip HCI also posts from the main thread. Only a radio fibre can
    // yield for queue space. The controller propagates a failed post to HCI.
    int btblecontroller_queue_send(Queue* queue, void* message, int timeout)
        => rtos_queue_write(queue, message, in_task() ? timeout : 0, false) == 0;
    int btblecontroller_queue_send_fromisr(Queue* queue, void* message)
        => rtos_queue_write(queue, message, 0, true) == 0;
    int btblecontroller_queue_recv(Queue* queue, void* message, int timeout)
        => rtos_queue_read(queue, message, timeout, false) == 0;
}
