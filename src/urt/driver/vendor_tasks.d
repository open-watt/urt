/// Runs a vendor driver's RTOS tasks as cooperative fibres.
///
/// Vendor radio stacks are written for a preemptive RTOS. Each of their tasks
/// becomes a fibre, and each blocking primitive yields with an event that says
/// when the wait can finish. `service_tasks` resumes ready tasks in priority
/// order from the main loop, so vendor code never runs concurrently with uRT.
module urt.driver.vendor_tasks;

import urt.driver.irq : irq_critical;
import urt.fibre : AwakenEvent, Fibre, ResumeHandler, yield;
import urt.mem : strcmp;
import urt.mem.alloc : alloc, free;
import urt.mem.ring : RingBuffer;
import urt.time : get_time, msecs;
import urt.util : InPlace;

nothrow @nogc:


alias TaskEntry = extern(C) void function(void*) nothrow @nogc;

struct Task
{
    Fibre* fibre;
    TaskEntry entry;
    void* context;
    Task* next;
    uint priority;
    uint notifications;
    bool stopped;
    ubyte id;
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

/// Brackets each resume for tracing. The value `trace_enter` returns is passed back to `trace_exit`.
__gshared uint function(ubyte id) nothrow @nogc trace_enter;
__gshared void function(uint previous) nothrow @nogc trace_exit;

void service_tasks()
{
    for (auto task = tasks; task; )
    {
        auto next = task.next;
        if (!task.stopped && !task.fibre.is_finished &&
            (!task.waiting || task.waiting.ready()))
        {
            const previous = trace_enter ? trace_enter(task.id) : 0;
            running = task;
            task.fibre.resume();
            running = null;
            if (trace_exit)
                trace_exit(previous);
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

/// Higher priorities run first within a service pass. Returns null when out of memory.
Task* task_create(TaskEntry entry, const(char)* name, size_t stack_bytes, void* context, uint priority, ubyte id = 0)
{
    auto task = alloc!Task();
    if (!task)
        return null;

    task.fibre = alloc!Fibre(&run_task, &task_yielded, task, stack_bytes);
    if (!task.fibre || !task.fibre.valid())
    {
        if (task.fibre)
            free(task.fibre);
        free(task);
        return null;
    }

    task.entry = entry;
    task.context = context;
    task.priority = priority;
    task.id = id;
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
    return task;
}

/// Stops `task`, or the running task when null. A task stopping itself is not resumed.
void task_stop(Task* task)
{
    if (!task)
        task = running;
    assert(task);
    task.stopped = true;
    if (task is running)
        yield();
}

/// The running vendor task, or a stand-in for the main loop.
Task* current_task() => running ? running : &main_task;

bool in_task() => running !is null;

Task* find_task(const(char)* name)
{
    for (auto task = tasks; task; task = task.next)
        if (!task.stopped && strcmp(task.name.ptr, name) == 0)
            return task;
    return null;
}

void task_notify(Task* task)
{
    auto guard = irq_critical();
    if (task.notifications < int.max)
        ++task.notifications;
}

uint task_take_notifications(int milliseconds)
{
    auto task = current_task();
    uint count;
    wait_for(milliseconds, () {
        auto guard = irq_critical();
        count = task.notifications;
        task.notifications = 0;
        return count != 0;
    });
    return count;
}

void task_sleep(int milliseconds)
{
    if (milliseconds > 0)
        wait_for(milliseconds, () => false);
    else if (running)
        yield();
}

/// Retries `try_operation` until it succeeds or `milliseconds` pass; negative waits forever and zero tries once.
bool wait_for(int milliseconds, scope bool delegate() nothrow @nogc try_operation)
{
    if (try_operation())
        return true;
    if (!milliseconds)
        return false;

    assert(running, "A blocking vendor call must run in a vendor task");
    auto event = InPlace!TaskWait(milliseconds, try_operation);
    yield(event);
    running.waiting = null;
    return event.succeeded;
}

Queue* queue_create(uint width, uint capacity)
{
    if (!width || !capacity || capacity > (size_t.max - 1) / width)
        return null;
    auto queue = alloc!Queue();
    if (!queue)
        return null;
    queue.ring.buffer = alloc(size_t(capacity) * width + 1);
    if (!queue.ring.buffer.length)
    {
        free(queue);
        return null;
    }
    queue.width = width;
    return queue;
}

void queue_delete(Queue* queue)
{
    free(queue.ring.buffer);
    free(queue);
}

bool queue_is_empty(Queue* queue)
{
    auto guard = irq_critical();
    return queue.ring.empty();
}

uint queue_pending(Queue* queue)
{
    auto guard = irq_critical();
    return cast(uint)(queue.ring.pending() / queue.width);
}

bool queue_write(Queue* queue, const(void)* message, int milliseconds, bool isr)
{
    const written = wait_for(isr ? 0 : milliseconds, () {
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
    return written;
}

bool queue_read(Queue* queue, void* message, int milliseconds, bool isr)
{
    auto reader = !isr ? running : null;
    if (reader)
        reader.read_queue = queue;
    const read = wait_for(isr ? 0 : milliseconds, () {
        auto guard = irq_critical();
        if (queue.ring.pending() < queue.width)
            return false;
        return queue.ring.read(message[0 .. queue.width]) == queue.width;
    });
    if (reader)
        reader.read_queue = null;
    return read;
}

bool semaphore_signal(Semaphore* sem)
{
    auto guard = irq_critical();
    if (sem.count == sem.maximum)
        return false;
    ++sem.count;
    return true;
}

bool semaphore_wait(Semaphore* sem, int milliseconds)
{
    return wait_for(milliseconds, () {
        auto guard = irq_critical();
        if (!sem.count)
            return false;
        --sem.count;
        return true;
    });
}

bool mutex_lock(Mutex* mutex, int milliseconds = -1)
{
    auto owner = current_task();
    return wait_for(milliseconds, () {
        if (mutex.owner)
            return false;
        mutex.owner = owner;
        return true;
    });
}

void mutex_unlock(Mutex* mutex)
{
    assert(mutex.owner is current_task());
    mutex.owner = null;
}


private:

__gshared Task main_task;
__gshared Task* tasks;
__gshared Task* running;

void run_task(void* context)
{
    auto task = cast(Task*)context;
    task.entry(task.context);
}

ResumeHandler task_yielded(ref Fibre fibre, AwakenEvent event)
{
    running.waiting = event;
    return null;
}

ulong now() => get_time().ticks;

extern(C++) final class TaskWait : AwakenEvent
{
    extern(D) nothrow @nogc:

    this(int milliseconds, scope bool delegate() nothrow @nogc operation) @trusted
    {
        deadline = milliseconds < 0 ? ulong.max : now() + msecs(milliseconds).ticks;
        this.operation = operation;
    }

    override bool ready()
    {
        succeeded = operation();
        return succeeded || now() >= deadline;
    }

    ~this() {}

    ulong deadline;
    bool delegate() nothrow @nogc operation;
    bool succeeded;
}


unittest
{
    __gshared Semaphore sem = Semaphore(1, 0);
    __gshared char[8] log = 0;
    __gshared uint logged;
    __gshared bool timed_out;

    static void record(char c) nothrow @nogc
    {
        log[logged++] = c;
    }

    extern(C) static void waiter(void*) nothrow @nogc
    {
        record('w');
        semaphore_wait(&sem, -1);
        record('W');
        timed_out = !semaphore_wait(&sem, 1);
        task_stop(null);
        record('x');
    }

    extern(C) static void signaller(void*) nothrow @nogc
    {
        record('s');
        semaphore_signal(&sem);
        task_sleep(0);
        record('S');
    }

    assert(task_create(&signaller, "low", 16 * 1024, null, 1));
    assert(task_create(&waiter, "high", 16 * 1024, null, 2));
    assert(find_task("high") && !find_task("none"));

    service_tasks();
    assert(log[0 .. logged] == "ws");
    service_tasks();
    assert(log[0 .. logged] == "wsWS");

    for (uint i = 0; tasks && i < 100_000; ++i)
        service_tasks();
    assert(!tasks && timed_out);
    assert(log[0 .. logged] == "wsWS");
}

version (Windows) {}
else version (FreeRTOS) {}
else unittest
{
    import urt.mem.reclaim;

    __gshared uint runs;
    extern(C) static void run(void*) nothrow @nogc
    {
        ++runs;
    }

    // co_create rejects a stack too small for the saved registers before it allocates.
    assert(!task_create(&run, "short", 16, null, 1) && !tasks);

    // A valid size that no 32-bit heap can supply, so the task and fibre exist when the stack fails.
    static if (size_t.sizeof == 4 && is(typeof(memory_in_use())))
    {
        __gshared size_t failures, held;
        static ReclaimResult note_failure(size_t) nothrow @nogc
        {
            ++failures;
            held = memory_in_use();
            return ReclaimResult.exhausted;
        }

        // The least willing runs last, after the caches have been trimmed.
        assert(register_reclaimer(&note_failure, 0, true));
        scope (exit) unregister_reclaimer(&note_failure);
        assert(!task_create(&run, "large", 0xF000_0000, null, 1) && !tasks);
        assert(failures == 1 && memory_in_use() + Task.sizeof + Fibre.sizeof <= held);
    }

    assert(task_create(&run, "later", 16 * 1024, null, 1));
    service_tasks();
    service_tasks();
    assert(runs == 1 && !tasks);
}
