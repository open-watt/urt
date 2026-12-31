module urt.driver.bl618.wifi_rtos;

version (BL618):

import urt.driver.baremetal.heap : free_c = free, malloc;
import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.driver.irq : irq_global_disable, irq_global_set;
import urt.driver.vendor_tasks;
import urt.mem.alloc : alloc, free;
import urt.system : get_sysinfo;

nothrow @nogc:


void service_radio_tasks()
{
    version (BL618WifiTrace)
    {
        import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_restore;
        trace_enter = (ubyte id) => trace_checkpoint(cast(ushort)(0x100 | id));
        trace_exit = &trace_restore;
    }
    service_tasks();
}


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
        => !queue_write(queue, message, timeout, isr);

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

    int rtos_semaphore_signal(Semaphore* sem, bool isr) => !semaphore_signal(sem);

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

    void bl618_lwip_sys_init() {}
    uint sys_now() => rtos_now(false);
    uint sys_jiffies() => sys_now();
    uint sys_arch_protect() => irq_global_disable();
    void sys_arch_unprotect(uint enabled) { irq_global_set(enabled != 0); }

    Task* sys_thread_new(const(char)* name, TaskEntry entry, void* context, int stack_words, int priority)
    {
        if (stack_words <= 0 || stack_words > ushort.max || priority < 0)
            return null;
        Task* task;
        rtos_task_create(entry, name, 0, cast(ushort)stack_words, context, cast(uint)priority, &task);
        return task;
    }

    byte sys_mbox_new(Queue** mailbox, int depth)
        => rtos_queue_create((void*).sizeof, depth, mailbox) == 0 ? 0 : -1;

    void sys_mbox_free(Queue** mailbox)
    {
        rtos_queue_delete(*mailbox);
        *mailbox = null;
    }

    void sys_mbox_post(Queue** mailbox, void* message)
    {
        const result = rtos_queue_write(*mailbox, &message, -1, false);
        assert(result == 0);
    }

    byte sys_mbox_trypost(Queue** mailbox, void* message)
        => rtos_queue_write(*mailbox, &message, 0, false) == 0 ? 0 : -1;

    byte sys_mbox_trypost_fromisr(Queue** mailbox, void* message)
        => rtos_queue_write(*mailbox, &message, 0, true) == 0 ? 0 : -1;

    uint sys_arch_mbox_fetch(Queue** mailbox, void** message, uint milliseconds)
    {
        void* discarded;
        immutable start = sys_now();
        if (rtos_queue_read(*mailbox, message ? message : &discarded, lwip_timeout(milliseconds), false))
            return uint.max;
        return sys_now() - start;
    }

    uint sys_arch_mbox_tryfetch(Queue** mailbox, void** message)
    {
        void* discarded;
        return rtos_queue_read(*mailbox, message ? message : &discarded, 0, false) ? uint.max : 0;
    }

    int sys_mbox_valid(Queue** mailbox) => mailbox && *mailbox;
    void sys_mbox_set_invalid(Queue** mailbox) { *mailbox = null; }

    byte sys_sem_new(Semaphore** sem, ubyte initial)
        => rtos_semaphore_create(sem, 1, initial) == 0 ? 0 : -1;

    void sys_sem_free(Semaphore** sem)
    {
        rtos_semaphore_delete(*sem);
        *sem = null;
    }

    void sys_sem_signal(Semaphore** sem) { rtos_semaphore_signal(*sem, false); }

    uint sys_arch_sem_wait(Semaphore** sem, uint milliseconds)
    {
        immutable start = sys_now();
        if (rtos_semaphore_wait(*sem, lwip_timeout(milliseconds)))
            return uint.max;
        return sys_now() - start;
    }

    int sys_sem_valid(Semaphore** sem) => sem && *sem;
    void sys_sem_set_invalid(Semaphore** sem) { *sem = null; }

    byte sys_mutex_new(Mutex** mutex) => rtos_mutex_create(mutex) == 0 ? 0 : -1;
    void sys_mutex_lock(Mutex** mutex) { rtos_mutex_lock(*mutex); }
    void sys_mutex_unlock(Mutex** mutex) { rtos_mutex_unlock(*mutex); }

    void sys_mutex_free(Mutex** mutex)
    {
        rtos_mutex_delete(*mutex);
        *mutex = null;
    }

    int sys_mutex_valid(Mutex** mutex) => mutex && *mutex;
    void sys_mutex_set_invalid(Mutex** mutex) { *mutex = null; }
}


private:

int lwip_timeout(uint milliseconds)
    => milliseconds == 0 ? -1 : (milliseconds > int.max ? int.max : cast(int)milliseconds);
