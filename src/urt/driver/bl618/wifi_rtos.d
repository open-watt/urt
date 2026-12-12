module urt.driver.bl618.wifi_rtos;

version (BL618):

import urt.driver.baremetal.heap : free_c = free, malloc;
import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.driver.irq : irq_critical, irq_global_disable, irq_global_set;
import urt.fibre : AwakenEvent, Fibre, ResumeHandler, yield;
import urt.mem : strcmp;
import urt.mem.alloc : alloc, free;
import urt.mem.ring : RingBuffer;
import urt.system : get_sysinfo;
import urt.util : InPlace;

version (BL618WifiTrace)
    import urt.driver.bl618.wifi_trace : trace_checkpoint, trace_restore;

nothrow @nogc:


void service_radio_tasks()
{
    for (auto task = tasks; task; )
    {
        auto next = task.next;
        if (!task.stopped && !task.fibre.is_finished &&
            (!task.waiting || task.waiting.ready()))
        {
            version (BL618WifiTrace)
                const previous = trace_checkpoint(cast(ushort)(0x100 | task.id));
            running = task;
            task.fibre.resume();
            running = null;
            version (BL618WifiTrace) trace_restore(previous);
        }
        task = next;
    }

    for (auto link = &tasks; *link; )
    {
        auto task = *link;
        if (task.stopped || task.fibre.is_finished)
        {
            *link = task.next;
            task.fibre.abandon();
            free(task.fibre);
            free(task);
        }
        else
            link = &task.next;
    }
}


extern(C)
{
    alias TaskEntry = void function(void*) nothrow @nogc;

    int rtos_init() => 0;
    uint rtos_now(bool isr) => cast(uint)monotonic_ms();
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
        if (out_task)
            *out_task = null;
        auto task = alloc!Task();
        if (!task)
            return 1;

        task.fibre = alloc!Fibre(&run_task, &radio_yielded, task, size_t(stack_words) * uint.sizeof);
        if (!task.fibre)
        {
            free(task);
            return 1;
        }

        task.entry = entry;
        task.context = context;
        task.priority = priority;
        version (BL618WifiTrace) task.id = cast(ubyte)task_id;
        if (name)
            foreach (i, ref c; task.name[0 .. $ - 1])
            {
                c = name[i];
                if (!c)
                    break;
            }

        auto link = &tasks;
        while (*link && (*link).priority >= priority)
            link = &(*link).next;
        task.next = *link;
        *link = task;
        if (out_task)
            *out_task = task;
        return 0;
    }

    void rtos_task_delete(Task* task)
    {
        if (!task)
            task = running;
        assert(task);
        task.stopped = true;
        if (task is running)
            yield();
    }

    Task* rtos_get_task_handle() => running ? running : &main_task;

    Task* xTaskGetHandle(const(char)* name)
    {
        for (auto task = tasks; task; task = task.next)
            if (!task.stopped && strcmp(task.name.ptr, name) == 0)
                return task;
        return null;
    }

    void rtos_task_suspend(int milliseconds)
    {
        if (milliseconds > 0)
            wait_for(milliseconds, () => false);
    }

    int rtos_task_init_notification(Task* task) => 0;

    int rtos_task_wait_notification(int timeout)
    {
        auto task = rtos_get_task_handle();
        uint count;
        wait_for(timeout, () {
            auto guard = irq_critical();
            count = task.notifications;
            task.notifications = 0;
            return count != 0;
        });
        return cast(int)count;
    }

    void rtos_task_notify(Task* task, bool isr)
    {
        auto guard = irq_critical();
        if (task.notifications < int.max)
            ++task.notifications;
    }

    int rtos_queue_create(int width, int capacity, Queue** out_queue)
    {
        *out_queue = null;
        if (width <= 0 || capacity <= 0 || uint(capacity) > (size_t.max - 1) / uint(width))
            return -1;

        auto queue = alloc!Queue();
        if (!queue)
            return -1;
        queue.ring.buffer = alloc(size_t(capacity) * width + 1);
        if (!queue.ring.buffer.length)
        {
            free(queue);
            return -1;
        }
        queue.width = cast(uint)width;
        *out_queue = queue;
        return 0;
    }

    void rtos_queue_delete(Queue* queue)
    {
        free(queue.ring.buffer);
        free(queue);
    }

    bool rtos_queue_is_empty(Queue* queue)
    {
        auto guard = irq_critical();
        return queue.ring.empty();
    }

    int rtos_queue_write(Queue* queue, const(void)* message, int timeout, bool isr)
    {
        const written = wait_for(isr ? 0 : timeout, () {
            auto guard = irq_critical();
            return queue.ring.write(message[0 .. queue.width]) == queue.width;
        });
        if (written && !isr && running)
        {
            // Vendor task code can use the state set by a higher-priority
            // receiver as soon as the send returns.
            for (auto task = tasks; task && task.priority > running.priority; task = task.next)
            {
                if (!task.stopped && task.waiting && task.read_queue is queue)
                {
                    yield();
                    break;
                }
            }
        }
        return !written;
    }

    int rtos_queue_read(Queue* queue, void* message, int timeout, bool isr)
    {
        auto reader = !isr ? running : null;
        if (reader)
            reader.read_queue = queue;
        const read = wait_for(isr ? 0 : timeout, () {
            auto guard = irq_critical();
            if (queue.ring.pending() < queue.width)
                return false;
            return queue.ring.read(message[0 .. queue.width]) == queue.width;
        });
        if (reader)
            reader.read_queue = null;
        return !read;
    }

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
        auto guard = irq_critical();
        if (sem.count == sem.maximum)
            return 1;
        ++sem.count;
        return 0;
    }

    int rtos_semaphore_wait(Semaphore* sem, int timeout)
    {
        return !wait_for(timeout, () {
            auto guard = irq_critical();
            if (!sem.count)
                return false;
            --sem.count;
            return true;
        });
    }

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
        auto owner = rtos_get_task_handle();
        const acquired = wait_for(-1, () {
            if (mutex.owner)
                return false;
            mutex.owner = owner;
            return true;
        });
        assert(acquired);
    }

    void rtos_mutex_unlock(Mutex* mutex)
    {
        assert(mutex.owner is rtos_get_task_handle());
        mutex.owner = null;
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

struct Task
{
    Fibre* fibre;
    TaskEntry entry;
    void* context;
    Task* next;
    uint priority;
    uint notifications;
    bool stopped;
    version (BL618WifiTrace) ubyte id;
    AwakenEvent waiting;
    Queue* read_queue;
    char[16] name = 0;
}

struct Queue
{
    RingBuffer!() ring;
    uint width;
}

struct Semaphore
{
    int maximum;
    int count;
}

struct Mutex
{
    Task* owner;
}

__gshared Task main_task;
__gshared Task* tasks;
__gshared Task* running;

void run_task(void* context)
{
    auto task = cast(Task*)context;
    task.entry(task.context);
}

ResumeHandler radio_yielded(ref Fibre fibre, AwakenEvent event)
{
    running.waiting = event;
    return null;
}

ulong monotonic_ms() => mtime_read() / (mtime_freq_hz / 1000);

int lwip_timeout(uint milliseconds)
    => milliseconds == 0 ? -1 : (milliseconds > int.max ? int.max : cast(int)milliseconds);

bool wait_for(int milliseconds, scope bool delegate() nothrow @nogc try_operation)
{
    if (try_operation())
        return true;
    if (!milliseconds)
        return false;

    assert(running, "A blocking vendor call must run in a radio task");
    auto event = InPlace!RadioWait(milliseconds, try_operation);
    yield(event);
    running.waiting = null;
    return event.succeeded;
}

extern(C++) final class RadioWait : AwakenEvent
{
    extern(D) nothrow @nogc:

    this(int milliseconds, scope bool delegate() nothrow @nogc operation) @trusted
    {
        deadline = milliseconds < 0 ? ulong.max : monotonic_ms() + milliseconds;
        this.operation = operation;
    }

    override bool ready()
    {
        succeeded = operation();
        return succeeded || monotonic_ms() >= deadline;
    }

    ~this() {}

    ulong deadline;
    bool delegate() nothrow @nogc operation;
    bool succeeded;
}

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
        => rtos_queue_write(queue, message, running ? timeout : 0, false) == 0;
    int btblecontroller_queue_send_fromisr(Queue* queue, void* message)
        => rtos_queue_write(queue, message, 0, true) == 0;
    int btblecontroller_queue_recv(Queue* queue, void* message, int timeout)
        => rtos_queue_read(queue, message, timeout, false) == 0;
}
