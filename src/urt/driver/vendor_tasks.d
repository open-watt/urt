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
import urt.time : get_time, MonoTime, msecs;
import urt.util : InPlace;

nothrow @nogc:

// For vendor code that deletes what its tasks wait on, or keeps the handles of tasks that have ended.
version (BK7258)
    enum bool tracks_tasks = true;
else version (BekenNative)
    enum bool tracks_tasks = true;
else version (BL618)
    enum bool tracks_tasks = true;
else version (BL808_M0)
    enum bool tracks_tasks = true;
else version (AmebaD)
    enum bool tracks_tasks = true;
else version (unittest)
    enum bool tracks_tasks = true;
else
    enum bool tracks_tasks = false;

// For drivers that run from events, so a change from outside the tasks has to ask for a pass.
version (BK7258)
    enum bool has_pass_request = true;
else version (AmebaD)
    enum bool has_pass_request = true;
else version (unittest)
    enum bool has_pass_request = true;
else
    enum bool has_pass_request = false;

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
    static if (tracks_tasks)
    {
        size_t token;
        void* wait_target;
        ulong deadline = ulong.max;
    }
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

/// Asks the main loop for a pass when an interrupt or the main loop may have made a task ready. May run in an interrupt.
static if (has_pass_request)
    __gshared void function() nothrow @nogc request_pass;

/// Monotonic ticks until which the caller may idle if no driver wakes it.
/// Zero requests another pass. An infinite wait needs an external wake.
/// Polling ready() here would consume a queued message before resume.
static if (tracks_tasks)
ulong next_task_deadline()
{
    ulong earliest = ulong.max;
    for (auto task = tasks; task; task = task.next)
    {
        if (task.stopped || task.fibre.is_finished)
            continue;
        if (!task.waiting)
            return 0;
        if (task.deadline < earliest)
            earliest = task.deadline;
    }
    return earliest;
}

/// `next_task_deadline` as the service deadline of a driver whose interrupts ask for a pass. MonoTime.init means none.
static if (tracks_tasks)
MonoTime tasks_due()
{
    const due = next_task_deadline();
    return due == ulong.max ? MonoTime.init : due ? MonoTime(due) : get_time();
}

/// Returns whether any task ran, in which case another may now be ready.
bool service_tasks()
{
    bool ran;
    for (auto task = tasks; task; )
    {
        auto next = task.next;
        if (!task.stopped && !task.fibre.is_finished &&
            (!task.waiting || task.waiting.ready()))
        {
            const previous = trace_enter ? trace_enter(task.id) : 0;
            ran = true;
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
    return ran;
}

/// Higher priorities run first within a service pass. Returns null when out of memory.
Task* task_create(TaskEntry entry, const(char)* name, size_t stack_bytes, void* context, uint priority, ubyte id = 0)
{
    static if (tracks_tasks)
        if (last_token == size_t.max)
            return null;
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

    static if (tracks_tasks)
        task.token = ++last_token;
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
    changed_from_outside();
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
    else
        changed_from_outside();
}

// SDK task handles can outlive the fibre. Never reuse a retired token.
static if (tracks_tasks)
size_t task_token(Task* task) => task ? task.token : 0;

static if (tracks_tasks)
Task* task_by_token(size_t token)
{
    for (auto task = tasks; task; task = task.next)
        if (task.token == token && !task.stopped && !task.fibre.is_finished)
            return task;
    return null;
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
    {
        auto guard = irq_critical();
        if (task.notifications < int.max)
            ++task.notifications;
    }
    changed_from_outside();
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
bool wait_for(int milliseconds, scope bool delegate() nothrow @nogc try_operation, void* target = null)
{
    if (try_operation())
        return true;
    if (!milliseconds)
        return false;

    assert(running, "A blocking vendor call must run in a vendor task");
    auto event = InPlace!TaskWait(milliseconds, try_operation);
    static if (tracks_tasks)
    {
        running.deadline = event.deadline;
        running.wait_target = target;
    }
    yield(event);
    static if (tracks_tasks)
    {
        running.wait_target = null;
        running.deadline = ulong.max;
    }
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
    cancel_waiters(queue);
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

bool queue_write(Queue* queue, const(void)* message, int milliseconds, bool isr, bool front = false)
{
    const written = wait_for(isr ? 0 : milliseconds, () {
        auto guard = irq_critical();
        if (front)
            return queue.ring.try_prepend(message[0 .. queue.width]);
        return queue.ring.write(message[0 .. queue.width]) == queue.width;
    }, queue);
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
    if (written)
        changed_from_outside();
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
    }, queue);
    if (reader)
        reader.read_queue = null;
    if (read)
        changed_from_outside();
    return read;
}

void semaphore_delete(Semaphore* sem)
{
    cancel_waiters(sem);
    free(sem);
}

bool semaphore_signal(Semaphore* sem)
{
    {
        auto guard = irq_critical();
        if (sem.count == sem.maximum)
            return false;
        ++sem.count;
    }
    changed_from_outside();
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
    }, sem);
}

void mutex_delete(Mutex* mutex)
{
    cancel_waiters(mutex);
    free(mutex);
}

bool mutex_lock(Mutex* mutex, int milliseconds = -1)
{
    auto owner = current_task();
    return wait_for(milliseconds, () {
        if (mutex.owner)
            return false;
        mutex.owner = owner;
        return true;
    }, mutex);
}

void mutex_unlock(Mutex* mutex)
{
    assert(mutex.owner is current_task());
    mutex.owner = null;
    // The main loop takes and releases some of these in every pass, so ask only for a task that waits.
    static if (has_pass_request)
        for (auto task = running ? null : tasks; task; task = task.next)
            if (task.wait_target is mutex)
                return changed_from_outside();
}

private:

// A pass in which a task ran is followed by another, which also sees what an interrupt did meanwhile.
void changed_from_outside()
{
    static if (has_pass_request)
        if (!running && request_pass)
            request_pass();
}

// The adapter removes the interrupt-visible handle first. Resume cancelled
// waits as failures without polling a delegate that captured freed storage.
void cancel_waiters(void* target)
{
    static if (tracks_tasks)
        for (auto task = tasks; task; task = task.next)
            if (task.wait_target is target)
            {
                task.wait_target = null;
                task.read_queue = null;
                task.waiting = null;
                changed_from_outside();
            }
}

static if (tracks_tasks)
    __gshared size_t last_token;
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

    // Radio tasks can outlive their tests. Only run the tasks under test here.
    auto saved = tasks;
    tasks = null;
    scope (exit) tasks = saved;

    assert(task_create(&signaller, "low", 16 * 1024, null, 1));
    assert(task_create(&waiter, "high", 16 * 1024, null, 2));
    assert(find_task("high") && !find_task("none"));

    assert(next_task_deadline() == 0);
    assert(tasks_due() && service_tasks());
    assert(log[0 .. logged] == "ws");
    assert(next_task_deadline() == 0);
    service_tasks();
    assert(log[0 .. logged] == "wsWS");
    assert(next_task_deadline() != ulong.max);

    for (uint i = 0; tasks && i < 100_000; ++i)
        service_tasks();
    assert(!tasks && timed_out);
    assert(next_task_deadline() == ulong.max && !tasks_due() && !service_tasks());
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

    // Radio tasks can outlive their tests. Only run the tasks under test here.
    auto saved = tasks;
    tasks = null;
    scope (exit) tasks = saved;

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

unittest
{
    __gshared uint received;
    extern(C) static void reader(void* arg) nothrow @nogc
    {
        auto queue = cast(Queue*)arg;
        assert(queue_read(queue, &received, 10_000, false));
        queue_read(queue, &received, -1, false);
    }

    // Radio tasks can outlive their tests. Only run the tasks under test here.
    auto saved = tasks;
    tasks = null;
    scope (exit) tasks = saved;

    auto queue = queue_create(uint.sizeof, 1);
    assert(queue);
    scope (exit) queue_delete(queue);
    auto task = task_create(&reader, "reader", 4096, queue, 1);
    assert(task);
    service_tasks();
    immutable deadline = next_task_deadline();
    assert(deadline > now() && deadline < ulong.max);
    uint word = 23;
    assert(queue_write(queue, &word, 0, true));
    assert(next_task_deadline() == deadline && queue_pending(queue) == 1);
    service_tasks();
    assert(received == word && queue_is_empty(queue));
    assert(next_task_deadline() == ulong.max);
    task_stop(task);
    service_tasks();
    task = task_create(&reader, "cancel", 4096, queue, 1);
    assert(task && next_task_deadline() == 0);
    task_stop(task);
    assert(next_task_deadline() == ulong.max);
    service_tasks();
}

unittest
{
    auto queue = queue_create(uint.sizeof, 2);
    assert(queue);
    scope (exit) queue_delete(queue);
    uint a = 0x11223344, b = 0x55667788, got;
    foreach (i; 0 .. 9)
    {
        assert(queue_write(queue, &a, 0, false));
        assert(queue_write(queue, &b, 0, true, true));
        assert(!queue_write(queue, &a, 0, true, true));
        assert(queue_read(queue, &got, 0, false) && got == b);
        assert(queue_read(queue, &got, 0, false) && got == a);
        assert(queue_is_empty(queue));
    }
}

unittest
{
    __gshared Queue* empty, full;
    __gshared Semaphore* gate;
    __gshared Mutex* lock;
    __gshared uint cancelled;

    extern(C) static void waiter(void* arg) nothrow @nogc
    {
        uint word;
        switch (cast(size_t)arg)
        {
            case 0: assert(!queue_read(empty, &word, -1, false)); break;
            case 1: assert(!queue_write(full, &word, 5000, false)); break;
            case 2: assert(!semaphore_wait(gate, -1)); break;
            case 3: assert(!mutex_lock(lock)); break;
            default: assert(false);
        }
        ++cancelled;
    }

    auto saved = tasks;
    tasks = null;
    scope (exit) tasks = saved;
    empty = queue_create(uint.sizeof, 1);
    full = queue_create(uint.sizeof, 1);
    gate = alloc!Semaphore();
    lock = alloc!Mutex();
    assert(empty && full && gate && lock);
    gate.maximum = 1;
    uint word;
    assert(queue_write(full, &word, 0, true) && mutex_lock(lock));
    size_t[4] tokens;
    foreach (i, ref token; tokens)
    {
        auto t = task_create(&waiter, "blocked", 4096, cast(void*)i, 1);
        token = task_token(t);
        assert(token && task_by_token(token) is t);
    }
    service_tasks();
    assert(!cancelled);
    assert(queue_write(empty, &word, 0, true) && semaphore_signal(gate));
    mutex_unlock(lock);
    queue_delete(empty);
    queue_delete(full);
    semaphore_delete(gate);
    mutex_delete(lock);
    assert(next_task_deadline() == 0);
    service_tasks();
    assert(cancelled == 4 && !tasks);
    auto replacement = task_create(&waiter, "replacement", 4096, null, 1);
    assert(replacement);
    foreach (token; tokens)
        assert(!task_by_token(token));
    immutable token = task_token(replacement);
    task_stop(replacement);
    assert(!task_by_token(token));
    service_tasks();
    assert(!tasks && !task_by_token(token));
}

unittest
{
    __gshared Queue* empty, full;
    __gshared Semaphore* gate;
    __gshared Mutex* lock;
    __gshared uint requests, done;

    extern(C) static void waiter(void* arg) nothrow @nogc
    {
        uint word;
        switch (cast(size_t)arg)
        {
            case 0: queue_read(empty, &word, -1, false); break;
            case 1: queue_write(full, &word, -1, false); break;
            case 2: semaphore_wait(gate, -1); break;
            case 3:
                if (mutex_lock(lock))
                    mutex_unlock(lock);
                break;
            case 4: task_take_notifications(-1); break;
            default: assert(false);
        }
        ++done;
    }

    // Like a main loop that runs the tasks only when asked.
    static void expect_pass(uint finished) nothrow @nogc
    {
        assert(requests, "no pass was requested");
        requests = 0;
        while (service_tasks()) {}
        assert(done == finished && !requests);
    }

    auto saved = tasks;
    auto saved_request = request_pass;
    tasks = null;
    request_pass = () { ++requests; };
    scope (exit)
    {
        tasks = saved;
        request_pass = saved_request;
    }
    empty = queue_create(uint.sizeof, 1);
    full = queue_create(uint.sizeof, 1);
    gate = alloc!Semaphore();
    lock = alloc!Mutex();
    assert(empty && full && gate && lock);
    gate.maximum = 1;
    uint word;
    assert(queue_write(full, &word, 0, false));

    // With nobody waiting, a mutex changes nothing.
    requests = 0;
    assert(mutex_lock(lock));
    mutex_unlock(lock);
    assert(!requests && mutex_lock(lock));

    Task*[5] waiters;
    foreach (i, ref t; waiters)
    {
        t = task_create(&waiter, "waiter", 4096, cast(void*)i, 1);
        assert(t);
        expect_pass(0);
    }
    assert(queue_write(empty, &word, 0, false));
    expect_pass(1);
    assert(queue_read(full, &word, 0, false));
    expect_pass(2);
    assert(semaphore_signal(gate));
    expect_pass(3);
    mutex_unlock(lock);
    expect_pass(4);
    task_notify(waiters[4]);
    expect_pass(5);
    assert(!tasks);

    // Deleting what a task waits for also lets it run.
    done = 0;
    assert(mutex_lock(lock));
    assert(queue_pending(full) == 1);
    foreach (i; 0 .. 4)
        assert(task_create(&waiter, "waiter", 4096, cast(void*)i, 1));
    expect_pass(0);
    queue_delete(empty);
    expect_pass(1);
    queue_delete(full);
    expect_pass(2);
    semaphore_delete(gate);
    expect_pass(3);
    mutex_delete(lock);
    expect_pass(4);

    auto stopped = task_create(&waiter, "stopped", 4096, cast(void*)4, 1);
    expect_pass(4);
    task_stop(stopped);
    expect_pass(4);
    assert(!tasks);
}
