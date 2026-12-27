/// BK7238 SDK priorities count down from 9. Fibre priorities count up.
/// Blocking is permitted only in a scheduled fibre with IRQ and FIQ enabled.
/// Masked callers and handlers get a single nonblocking queue attempt.
/// The exception is an endless semaphore wait outside a fibre, which lets
/// interrupts in between attempts.
/// Only UINT_MAX waits forever. Finite waits truncate to 2 ms SDK ticks
/// and saturate at the largest even signed millisecond count.
module urt.driver.bk7231.radio_tasks;

version (BekenRadio) version = RadioTasks;
else version (BK7238) version (unittest) version = RadioTasks;
version (RadioTasks):

import ldc.attributes : target;
import urt.driver.bk7231.irq : irq_restore_mask, irq_save_mask;
import urt.driver.vendor_tasks;
import urt.driver.irq : irq_critical;
import urt.mem.alloc : alloc;

nothrow @nogc:

package:

extern(C):

int rtos_create_thread(size_t* handle, ubyte priority, const(char)* name, TaskEntry entry, uint bytes, void* context)
{
    if (!entry || !bytes || bytes > uint.max - 15 || interrupt())
        return failed;
    // SDK stacks are in bytes. Reserve space for the uRT wait object and
    // fibre context on the temperature worker's small C stack.
    immutable stack = bytes < 2048 ? 2048 : (bytes + 15) & ~15u;
    auto task = task_create(entry, name, stack, context, 9 - (priority > 9 ? 9 : priority));
    if (handle)
    {
        auto guard = irq_critical();
        *handle = task ? task_token(task) : 0;
    }
    if (!task)
        return failed;
    __wrap_app_set_sema();
    return ok;
}

int rtos_delete_thread(size_t* handle)
{
    if (interrupt() || (!handle && !in_task()))
        return failed;
    Task* task;
    if (handle)
    {
        size_t token;
        {
            auto guard = irq_critical();
            token = *handle;
            *handle = 0;
        }
        task = token ? task_by_token(token) : null;
        if (!task)
            return failed;
    }
    task_stop(task);
    return ok;
}

int rtos_delay_milliseconds(uint ms)
{
    if (!may_wait())
        return failed;
    task_sleep(ms < 2 ? 2 : wait_ms(ms & ~1u));
    return ok;
}

// Cooperative tasks only switch at a yield. Suppress those yields while
// scheduling is suspended, leaving IRQ delivery independent.
void rtos_lock_scheduling()
{
    if (!interrupt())
        ++suspended;
}

void rtos_unlock_scheduling()
{
    if (!interrupt())
    {
        assert(suspended);
        --suspended;
    }
}

int rtos_init_queue(Queue** queue, const(char)*, uint width, uint capacity)
{
    if (!queue || interrupt())
        return failed;
    auto q = queue_create(width, capacity);
    auto guard = irq_critical();
    *queue = q;
    return q ? ok : failed;
}

int rtos_deinit_queue(Queue** queue)
{
    if (!queue || interrupt())
        return failed;
    Queue* retired;
    {
        auto guard = irq_critical();
        retired = *queue;
        *queue = null;
    }
    if (retired)
    {
        queue_delete(retired);
        __wrap_app_set_sema();
    }
    return ok;
}

int rtos_push_to_queue(Queue** queue, void* message, uint timeout)
{
    if (!*queue || !queue_write(*queue, message, wait_ms(timeout), !may_wait()))
        return failed;
    __wrap_app_set_sema();
    return ok;
}

int rtos_pop_from_queue(Queue** queue, void* message, uint timeout)
{
    if (!*queue || !queue_read(*queue, message, wait_ms(timeout), !may_wait()))
        return failed;
    // A writer waiting for space may already have run in this pass.
    __wrap_app_set_sema();
    return ok;
}

int rtos_init_semaphore(Semaphore** sem, int maximum)
{
    if (!sem || maximum <= 0 || interrupt())
        return failed;
    auto s = alloc!Semaphore();
    if (s)
        s.maximum = maximum;
    auto guard = irq_critical();
    *sem = s;
    return s ? ok : failed;
}

int rtos_deinit_semaphore(Semaphore** sem)
{
    if (!sem || interrupt())
        return failed;
    Semaphore* retired;
    {
        auto guard = irq_critical();
        retired = *sem;
        *sem = null;
    }
    if (retired)
    {
        semaphore_delete(retired);
        __wrap_app_set_sema();
    }
    return ok;
}

int rtos_get_semaphore(Semaphore** sem, uint timeout)
{
    if (!*sem)
        return timeout_error;
    if (timeout == uint.max && !in_task() && !interrupt())
    {
        // Wi-Fi runs outside a task and sends beacons with interrupts masked. If Bluetooth has the radio, its
        // interrupt has to hand it back first. The SDK's RTOS enables interrupts here by switching tasks.
        immutable mask = irq_save_mask();
        while (!semaphore_wait(*sem, 0))
        {
            irq_restore_mask(0);
            irq_save_mask();
        }
        irq_restore_mask(mask);
        return ok;
    }
    return semaphore_wait(*sem, may_wait() ? wait_ms(timeout) : 0) ? ok : timeout_error;
}

int rtos_set_semaphore(Semaphore** sem)
{
    if (!*sem || !semaphore_signal(*sem))
        return failed;
    __wrap_app_set_sema();
    return ok;
}

int rtos_lock_mutex(Mutex** mutex)
    => *mutex && !interrupt() && mutex_lock(*mutex, may_wait() ? -1 : 0) ? ok : failed;

int rtos_unlock_mutex(Mutex** mutex)
{
    if (!*mutex || interrupt() || (*mutex).owner !is current_task())
        return failed;
    mutex_unlock(*mutex);
    __wrap_app_set_sema();
    return ok;
}

private:

extern(D):

enum ok = 0, failed = -1, timeout_error = -6722;
__gshared uint suspended;
extern(C) void __wrap_app_set_sema();

@target("no-thumb-mode")
pragma(inline, false)
uint status()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr) : : "memory"; }
    return cpsr;
}

bool interrupt()
{
    immutable mode = status() & 31;
    return mode == 0x11 || mode == 0x12;
}

bool may_wait()
    => in_task() && !suspended && !(status() & 0xc0) && !interrupt();

// The SDK truncates to two-millisecond ticks. Only UINT_MAX means forever.
int wait_ms(uint timeout)
{
    if (timeout == uint.max)
        return -1;
    return timeout > int.max ? int.max - 1 : cast(int)(timeout & ~1u);
}

unittest
{
    import urt.driver.bk7231.wifi : wifi_hw_set_ready_callback;
    import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;
    import urt.sync.event : Event;
    import urt.time : msecs;

    __gshared Queue* queue;
    __gshared Semaphore* sem;
    __gshared Event pending;
    __gshared uint received;
    extern(D) static void wake() nothrow @nogc { pending.set(); }
    extern(D) static void give(uint) nothrow @nogc { assert(rtos_set_semaphore(&sem) == ok); }
    extern(D) static void push(uint) nothrow @nogc
    {
        uint word = 38;
        assert(interrupt());
        assert(rtos_deinit_queue(&queue) == failed && queue);
        assert(rtos_deinit_semaphore(&sem) == failed && sem);
        assert(rtos_push_to_queue(&queue, &word, uint.max) == ok);
    }
    @target("no-thumb-mode")
    extern(C) static void reader(void*) nothrow @nogc
    {
        assert(current_task().fibre.stack_size() == 2048);
        assert(rtos_get_semaphore(&sem, uint.max) == ok);
        assert(rtos_pop_from_queue(&queue, &received, uint.max) == ok);
        assert(received == 37);
        assert(rtos_pop_from_queue(&queue, &received, uint.max) == ok);
    }
    extern(C) static void writer(void*) nothrow @nogc
    {
        assert(rtos_set_semaphore(&sem) == ok);
    }

    extern(C) static void cancelled_reader(void*) nothrow @nogc
    {
        assert(rtos_pop_from_queue(&queue, &received, uint.max) == failed);
        ++received;
    }
    extern(C) static void cancelled_waiter(void*) nothrow @nogc
    {
        assert(rtos_get_semaphore(&sem, uint.max) == timeout_error);
        ++received;
    }

    assert(wait_ms(1) == 0 && wait_ms(3) == 2 && wait_ms(uint.max) == -1);
    assert(rtos_init_queue(&queue, null, uint.sizeof, 1) == ok);
    assert(rtos_init_semaphore(&sem, 1) == ok);
    assert(pending.init());
    scope (exit) pending.destroy();
    wifi_hw_set_ready_callback(&wake);
    scope (exit) wifi_hw_set_ready_callback(null);
    assert(rtos_create_thread(null, 1, "reader", &reader, 1024, null) == ok);
    assert(rtos_create_thread(null, 4, "writer", &writer, 4096, null) == ok);
    assert(pending.try_wait());
    pending.reset();
    service_tasks();
    // A later task wakes a waiter that already ran this pass.
    assert(pending.try_wait() && next_task_deadline() == ulong.max);
    pending.reset();
    service_tasks();
    assert(!pending.try_wait() && next_task_deadline() == ulong.max);
    {
        auto guard = irq_critical();
        uint word = 37;
        assert(rtos_push_to_queue(&queue, &word, uint.max) == ok);
        assert(rtos_push_to_queue(&queue, &word, uint.max) == failed);
    }
    assert(pending.try_wait() && received == 0);
    service_tasks();
    assert(received == 37 && next_task_deadline() == ulong.max);
    pending.reset();
    slow_timer_set_oneshot(2, slow_timer_hz / 500, &push);
    assert(pending.wait(msecs(100)));
    service_tasks();
    assert(received == 38 && next_task_deadline() == ulong.max);
    size_t token;
    assert(rtos_create_thread(&token, 1, "cancel", &cancelled_reader, 2048, null) == ok);
    assert(rtos_create_thread(null, 2, "sem", &cancelled_waiter, 2048, null) == ok);
    service_tasks();
    assert(task_by_token(token) && received == 38);
    assert(rtos_deinit_queue(&queue) == ok && !queue);
    assert(rtos_deinit_semaphore(&sem) == ok && !sem);
    assert(rtos_push_to_queue(&queue, &received, 0) == failed);
    assert(rtos_set_semaphore(&sem) == failed);
    assert(rtos_init_queue(&queue, null, uint.sizeof, 1) == ok);
    assert(rtos_init_semaphore(&sem, 1) == ok);
    service_tasks();
    assert(received == 40 && !task_by_token(token));
    size_t fresh;
    assert(rtos_create_thread(&fresh, 1, "fresh", &writer, 2048, null) == ok);
    assert(rtos_delete_thread(&token) == failed && !token);
    assert(task_by_token(fresh));
    assert(rtos_delete_thread(&fresh) == ok && !fresh);
    service_tasks();
    assert(rtos_get_semaphore(&sem, 0) == timeout_error);
    // Outside a task, an interrupt can end an endless wait even if the caller masked it.
    slow_timer_set_oneshot(2, slow_timer_hz / 500, &give);
    {
        auto guard = irq_critical();
        assert(rtos_get_semaphore(&sem, uint.max) == ok);
        assert((status() & 0xc0) == 0xc0);
    }
    assert(rtos_deinit_queue(&queue) == ok);
    assert(rtos_deinit_semaphore(&sem) == ok);
}
