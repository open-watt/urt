/// The operating system services Realtek's WLAN driver calls, on uRT fibres.
///
/// The driver reaches its OS through `rtw_*` functions and the `osdep_service`
/// table, laid out as the SDK's FreeRTOS port builds them. Its threads run as
/// vendor tasks, semaphores and mutexes yield the calling task, and software
/// timers fire from the timer interrupt into a dedicated timer task. One RTOS
/// tick is one millisecond, as in the SDK.
module urt.driver.ameba.osdep;

version (AmebaD):

import urt.crypto.random : crypto_random_bytes;
import urt.driver.ameba.ble : ble_signal = signal;
import urt.driver.ameba.wifi : signal;
import urt.driver.baremetal.heap : free_c = free, malloc, calloc;
import urt.driver.irq : irq_global_disable, irq_global_set;
import urt.driver.timer : TimerRequest, oneshot_set, timer_cancel;
import urt.driver.vendor_tasks;
import urt.mem : memcmp, memcpy, memset;
import urt.mem.alloc : alloc, free;
import urt.time : get_time, msecs;

nothrow @nogc:


/// Runs the driver's ready tasks. Call from the main loop while the WLAN driver is open.
alias service_wlan_tasks = service_tasks;

/// Asks each open radio to run the driver's tasks soon. Usable in an interrupt.
package void wake_radios()
{
    signal();
    ble_signal();
}

extern(C):

struct list_head
{
    list_head* next;
    list_head* prev;
}

struct rtw_queue
{
    list_head queue;
    void* lock;
}

struct ATOMIC_T
{
    int counter;
}

/// `CONFIG_THREAD_COMM_SEMA` layout; the driver reads `blocked` and the semaphores directly.
struct task_struct
{
    const(char)* task_name;
    void* task;
    void* wakeup_sema;
    void* terminate_sema;
    uint blocked;
    uint callback_running;
}

alias thread_func_t = void function(void* context) nothrow @nogc;
alias TIMER_FUN = void function(void* timer) nothrow @nogc;

enum uint rtw_max_delay = 0xFFFFFFFF;

// ROM busy-waits, calibrated to the CPU clock.
void DelayUs(uint us);
void DelayMs(uint ms);


ubyte* rtw_malloc(uint size) => cast(ubyte*)malloc(size);
ubyte* rtw_zmalloc(uint size) => cast(ubyte*)calloc(1, size);

void rtw_mfree(ubyte* p, uint size)
{
    free_c(p);
}

ubyte* rtw_vmalloc(uint size) => rtw_malloc(size);
ubyte* rtw_zvmalloc(uint size) => rtw_zmalloc(size);

void rtw_vmfree(ubyte* p, uint size)
{
    free_c(p);
}

void rtw_memcpy(void* dst, const(void)* src, uint size)
{
    memcpy(dst, src, size);
}

int rtw_memcmp(const(void)* a, const(void)* b, uint size) => memcmp(a, b, size) == 0;

void rtw_memset(void* p, int c, uint size)
{
    memset(p, c, size);
}


void rtw_init_listhead(list_head* list)
{
    list.next = list;
    list.prev = list;
}

uint rtw_is_list_empty(list_head* head) => head.next is head;

void rtw_list_insert_head(list_head* node, list_head* head)
{
    list_insert(node, head, head.next);
}

void rtw_list_insert_tail(list_head* node, list_head* head)
{
    list_insert(node, head.prev, head);
}

void rtw_list_delete(list_head* node)
{
    node.next.prev = node.prev;
    node.prev.next = node.next;
    rtw_init_listhead(node);
}

void rtw_init_queue(rtw_queue* queue)
{
    rtw_init_listhead(&queue.queue);
    rtw_spinlock_init(&queue.lock);
}

uint rtw_queue_empty(rtw_queue* queue) => rtw_is_list_empty(&queue.queue);

uint rtw_end_of_queue_search(list_head* head, list_head* node) => head is node;


// Semaphores, counting without a practical limit as in the SDK

void rtw_init_sema(void** sema, int initial)
{
    *sema = alloc!Semaphore(Semaphore(int.max, initial));
}

void rtw_free_sema(void** sema)
{
    free(cast(Semaphore*)*sema);
    *sema = null;
}

void rtw_up_sema(void** sema)
{
    semaphore_signal(cast(Semaphore*)*sema);
    // Whatever a task does is followed by another pass, so only interrupts and the main loop have to ask for one.
    if (in_interrupt() || !in_task())
        wake_radios();
}

void rtw_up_sema_from_isr(void** sema)
{
    rtw_up_sema(sema);
}

/// Returns 1 when taken and 0 on timeout.
uint rtw_down_timeout_sema(void** sema, uint timeout_ms)
    => semaphore_wait(cast(Semaphore*)*sema, wait_ms(timeout_ms));

uint rtw_down_sema(void** sema) => rtw_down_timeout_sema(sema, rtw_max_delay);


// Mutexes and spinlocks. Tasks only switch where they block, so a spinlock is a mutex.

void rtw_mutex_init(void** mutex)
{
    *mutex = alloc!Mutex();
}

void rtw_mutex_free(void** mutex)
{
    free(cast(Mutex*)*mutex);
    *mutex = null;
}

void rtw_mutex_get(void** mutex)
{
    mutex_lock(cast(Mutex*)*mutex);
}

/// Returns 0 when locked and -1 on timeout.
int rtw_mutex_get_timeout(void** mutex, uint timeout_ms)
    => mutex_lock(cast(Mutex*)*mutex, wait_ms(timeout_ms)) ? 0 : -1;

void rtw_mutex_put(void** mutex)
{
    mutex_unlock(cast(Mutex*)*mutex);
}

int rtw_enter_critical_mutex(void** mutex, uint* irq)
{
    rtw_mutex_get(mutex);
    return 0;
}

void rtw_exit_critical_mutex(void** mutex, uint* irq)
{
    rtw_mutex_put(mutex);
}

void rtw_spinlock_init(void** lock)
{
    rtw_mutex_init(lock);
}

void rtw_spinlock_free(void** lock)
{
    rtw_mutex_free(lock);
}

void rtw_spin_lock(void** lock)
{
    rtw_mutex_get(lock);
}

void rtw_spin_unlock(void** lock)
{
    rtw_mutex_put(lock);
}

void rtw_enter_critical_bh(void** lock, uint* irq)
{
    rtw_spin_lock(lock);
}

void rtw_exit_critical_bh(void** lock, uint* irq)
{
    rtw_spin_unlock(lock);
}

void rtw_spinlock_irqsave(void** lock, uint* irq)
{
    save_and_cli();
    rtw_spin_lock(lock);
}

void rtw_spinunlock_irqsave(void** lock, uint* irq)
{
    rtw_spin_unlock(lock);
    restore_flags();
}


// Interrupt critical sections. They nest, and the outermost restores the entry state.

void save_and_cli()
{
    immutable enabled = irq_global_disable();
    if (critical_depth++ == 0)
        critical_enabled = enabled;
}

void restore_flags()
{
    assert(critical_depth);
    if (--critical_depth == 0)
        irq_global_set(critical_enabled);
}

void cli()
{
    irq_global_disable();
}

void rtw_enter_critical(void** lock, uint* irq)
{
    save_and_cli();
}

void rtw_exit_critical(void** lock, uint* irq)
{
    restore_flags();
}

void rtw_enter_critical_from_isr(void** lock, uint* irq)
{
    save_and_cli();
}

void rtw_exit_critical_from_isr(void** lock, uint* irq)
{
    restore_flags();
}

void rtw_cpu_lock()
{
    save_and_cli();
}

void rtw_cpu_unlock()
{
    restore_flags();
}


uint rtw_get_current_time() => cast(uint)(get_time().ticks / msecs(1).ticks);
uint rtw_systime_to_ms(uint ticks) => ticks;
uint rtw_ms_to_systime(uint ms) => ms;
uint rtw_systime_to_sec(uint ticks) => ticks / 1000;
uint rtw_sec_to_systime(uint seconds) => seconds * 1000;
int rtw_get_passing_time_ms(uint start) => cast(int)(rtw_get_current_time() - start);

/// Sleeps in a task. Outside one, as during the SDK's suspend flow, it waits on the CPU instead.
void rtw_msleep_os(int ms)
{
    if (in_task())
        task_sleep(ms);
    else if (ms > 0)
        DelayMs(ms);
}

void rtw_usleep_os(int us)
{
    if (us > 0) DelayUs(us);
}

void rtw_mdelay_os(int ms)
{
    rtw_msleep_os(ms);
}

void rtw_udelay_os(int us)
{
    rtw_usleep_os(us);
}

void rtw_yield_os()
{
    if (in_task())
        task_sleep(0);
}

void vTaskDelay(uint ticks)
{
    rtw_msleep_os(ticks);
}

uint xTaskGetTickCount() => rtw_get_current_time();


// Atomics. Interrupt handlers also update these counters.

void ATOMIC_SET(ATOMIC_T* v, int i)
{
    atomic_add(v, i - v.counter);
}

int ATOMIC_READ(ATOMIC_T* v) => *cast(shared int*)&v.counter;

void ATOMIC_ADD(ATOMIC_T* v, int i)
{
    atomic_add(v, i);
}

void ATOMIC_SUB(ATOMIC_T* v, int i)
{
    atomic_add(v, -i);
}

void ATOMIC_INC(ATOMIC_T* v)
{
    atomic_add(v, 1);
}

void ATOMIC_DEC(ATOMIC_T* v)
{
    atomic_add(v, -1);
}

int ATOMIC_ADD_RETURN(ATOMIC_T* v, int i) => atomic_add(v, i);
int ATOMIC_SUB_RETURN(ATOMIC_T* v, int i) => atomic_add(v, -i);
int ATOMIC_INC_RETURN(ATOMIC_T* v) => atomic_add(v, 1);
int ATOMIC_DEC_RETURN(ATOMIC_T* v) => atomic_add(v, -1);
int ATOMIC_DEC_AND_TEST(ATOMIC_T* v) => atomic_add(v, -1) == 0;


ulong rtw_modular64(ulong x, ulong y) => x % y;

/// The SDK seeds a software generator; WPA nonces need the uRT entropy source, and fail without one.
int rtw_get_random_bytes(void* dst, uint size)
    => crypto_random_bytes((cast(ubyte*)dst)[0 .. size]) ? 0 : -1;

uint rtw_getFreeHeapSize()
{
    import urt.system : get_sysinfo;
    const pool = get_sysinfo().pools[0];
    return cast(uint)(pool.total - pool.used);
}

int rtw_netif_queue_stopped(void* netdev) => 0;
void rtw_netif_wake_queue(void* netdev) {}
void rtw_netif_start_queue(void* netdev) {}
void rtw_netif_stop_queue(void* netdev) {}
void flush_signals_thread() {}

// KM4 never sleeps while the driver is open, so wake locks have nothing to hold.
void rtw_acquire_wakelock() {}
void rtw_release_wakelock() {}
void rtw_wakelock_timeout(uint timeout_ms) {}
ubyte rtw_get_scheduler_state() => 2;
void rtw_create_secure_context(uint stack_size) {}


// Threads. The driver's threads loop until `blocked` is set, signal `terminate_sema` and exit.

/// `stack_size` is in words. Returns 1 on success, as FreeRTOS's pdPASS.
int rtw_create_task(task_struct* task, const(char)* name, uint stack_size, uint priority, thread_func_t func, void* context)
{
    task.task_name = name;
    task.task = task_create(func, name, size_t(stack_size) * uint.sizeof, context, priority);
    return task.task !is null;
}

void rtw_delete_task(task_struct* task)
{
    if (!task.task)
        return;
    auto handle = cast(Task*)task.task;
    task.task = null;
    task_stop(handle);
}

void rtw_set_priority_task(void* task, uint priority) {}
int rtw_get_priority_task(void* task) => cast(int)(cast(Task*)task).priority;
void rtw_suspend_task(void* task) {}
void rtw_resume_task(void* task) {}
void rtw_thread_enter(char* name) {}

void rtw_thread_exit()
{
    task_stop(null);
}

void* rtw_get_current_TaskHandle() => current_task();


// Software timers. The callback receives the timer handle, as in FreeRTOS.

struct VendorTimer
{
    TimerRequest request;
    TIMER_FUN callback;
    void* id;
    uint period;
    bool auto_reload;
    bool active;
    bool due;
    VendorTimer* next_due;
}

VendorTimer* rtw_timerCreate(const(char)* name, uint period, uint auto_reload, void* id, TIMER_FUN callback)
{
    if (!timer_task)
        timer_task = task_create(&run_timers, "rtw_timer", 2048, null, timer_priority);
    if (!timer_task)
        return null;
    auto timer = alloc!VendorTimer();
    if (timer)
    {
        timer.callback = callback;
        timer.id = id;
        timer.period = period;
        timer.auto_reload = auto_reload != 0;
    }
    return timer;
}

uint rtw_timerDelete(VendorTimer* timer, uint block)
{
    rtw_timerStop(timer, block);
    unqueue(timer);
    free(timer);
    return 1;
}

uint rtw_timerIsTimerActive(VendorTimer* timer) => timer.active;

uint rtw_timerStop(VendorTimer* timer, uint block)
{
    timer.active = false;
    timer_cancel(timer.request);
    return 1;
}

uint rtw_timerStart(VendorTimer* timer, uint block) => arm(timer);

uint rtw_timerChangePeriod(VendorTimer* timer, uint period, uint block)
{
    timer.period = period;
    return arm(timer);
}

void* rtw_timerGetID(VendorTimer* timer) => timer.id;
uint rtw_timerReset(VendorTimer* timer, uint block) => arm(timer);

uint rtw_timerStartFromISR(VendorTimer* timer, int* woken) => arm(timer);
uint rtw_timerStopFromISR(VendorTimer* timer, int* woken) => rtw_timerStop(timer, 0);
uint rtw_timerResetFromISR(VendorTimer* timer, int* woken) => arm(timer);

uint rtw_timerChangePeriodFromISR(VendorTimer* timer, uint period, int* woken)
    => rtw_timerChangePeriod(timer, period, 0);


/// Function table the driver's ROM-facing code dispatches through, in `struct osdep_service_ops` order.
__gshared void*[90] osdep_service = [
    cast(void*)&rtw_vmalloc, cast(void*)&rtw_zvmalloc, cast(void*)&rtw_vmfree, cast(void*)&rtw_malloc, cast(void*)&rtw_zmalloc, cast(void*)&rtw_mfree,
    cast(void*)&rtw_memcpy, cast(void*)&rtw_memcmp, cast(void*)&rtw_memset,
    cast(void*)&rtw_init_sema, cast(void*)&rtw_free_sema, cast(void*)&rtw_up_sema, cast(void*)&rtw_up_sema_from_isr, cast(void*)&rtw_down_timeout_sema,
    cast(void*)&rtw_mutex_init, cast(void*)&rtw_mutex_free, cast(void*)&rtw_mutex_get, cast(void*)&rtw_mutex_get_timeout, cast(void*)&rtw_mutex_put,
    cast(void*)&rtw_enter_critical, cast(void*)&rtw_exit_critical, cast(void*)&rtw_enter_critical_from_isr, cast(void*)&rtw_exit_critical_from_isr,
    null, null, // rtw_enter_critical_bh and rtw_exit_critical_bh are wrapper-only in the SDK
    cast(void*)&rtw_enter_critical_mutex, cast(void*)&rtw_exit_critical_mutex, cast(void*)&rtw_cpu_lock, cast(void*)&rtw_cpu_unlock,
    cast(void*)&rtw_spinlock_init, cast(void*)&rtw_spinlock_free, cast(void*)&rtw_spin_lock, cast(void*)&rtw_spin_unlock,
    cast(void*)&rtw_spinlock_irqsave, cast(void*)&rtw_spinunlock_irqsave,
    null, null, null, null, null, // the driver uses no message queues
    cast(void*)&rtw_get_current_time, cast(void*)&rtw_systime_to_ms, cast(void*)&rtw_systime_to_sec, cast(void*)&rtw_ms_to_systime, cast(void*)&rtw_sec_to_systime,
    cast(void*)&rtw_msleep_os, cast(void*)&rtw_usleep_os, cast(void*)&rtw_mdelay_os, cast(void*)&rtw_udelay_os, cast(void*)&rtw_yield_os,
    cast(void*)&ATOMIC_SET, cast(void*)&ATOMIC_READ, cast(void*)&ATOMIC_ADD, cast(void*)&ATOMIC_SUB, cast(void*)&ATOMIC_INC, cast(void*)&ATOMIC_DEC,
    cast(void*)&ATOMIC_ADD_RETURN, cast(void*)&ATOMIC_SUB_RETURN, cast(void*)&ATOMIC_INC_RETURN, cast(void*)&ATOMIC_DEC_RETURN,
    cast(void*)&rtw_modular64, cast(void*)&rtw_get_random_bytes, cast(void*)&rtw_getFreeHeapSize,
    cast(void*)&rtw_create_task, cast(void*)&rtw_delete_task, null, cast(void*)&rtw_set_priority_task, cast(void*)&rtw_get_priority_task,
    cast(void*)&rtw_suspend_task, cast(void*)&rtw_resume_task, cast(void*)&rtw_thread_enter, cast(void*)&rtw_thread_exit,
    cast(void*)&rtw_timerCreate, cast(void*)&rtw_timerDelete, cast(void*)&rtw_timerIsTimerActive, cast(void*)&rtw_timerStop, cast(void*)&rtw_timerChangePeriod,
    cast(void*)&rtw_timerGetID, cast(void*)&rtw_timerStart, cast(void*)&rtw_timerStartFromISR, cast(void*)&rtw_timerStopFromISR,
    cast(void*)&rtw_timerResetFromISR, cast(void*)&rtw_timerChangePeriodFromISR, cast(void*)&rtw_timerReset,
    cast(void*)&rtw_acquire_wakelock, cast(void*)&rtw_release_wakelock, cast(void*)&rtw_wakelock_timeout,
    cast(void*)&rtw_get_scheduler_state, cast(void*)&rtw_create_secure_context, cast(void*)&rtw_get_current_TaskHandle,
];


extern(D):
private:

// Above the driver's own threads, so expiries are delivered before the work they gate.
enum uint timer_priority = 16;

__gshared uint critical_depth;
__gshared bool critical_enabled;
__gshared Task* timer_task;
__gshared VendorTimer* due_head;

void list_insert(list_head* node, list_head* prev, list_head* next)
{
    next.prev = node;
    node.next = next;
    node.prev = prev;
    prev.next = node;
}

bool in_interrupt()
{
    uint exception;
    asm nothrow @nogc { "mrs %0, ipsr" : "=r" (exception); }
    return exception != 0;
}

int wait_ms(uint timeout_ms) => timeout_ms == rtw_max_delay ? -1 : timeout_ms > int.max ? int.max : cast(int)timeout_ms;

int atomic_add(ATOMIC_T* v, int i)
{
    save_and_cli();
    immutable value = v.counter += i;
    restore_flags();
    return value;
}

uint arm(VendorTimer* timer)
{
    timer.active = true;
    immutable deadline = get_time().ticks + msecs(timer.period ? timer.period : 1).ticks;
    return oneshot_set(timer.request, deadline, &expired, timer);
}

// Timer interrupt: hand the expiry to the timer task.
void expired(void* context)
{
    auto timer = cast(VendorTimer*)context;
    save_and_cli();
    if (!timer.due)
    {
        timer.due = true;
        timer.next_due = due_head;
        due_head = timer;
    }
    restore_flags();
    wake_radios();
}

void unqueue(VendorTimer* timer)
{
    save_and_cli();
    for (auto link = &due_head; *link; link = &(*link).next_due)
    {
        if (*link is timer)
        {
            *link = timer.next_due;
            break;
        }
    }
    timer.due = false;
    restore_flags();
}

VendorTimer* take_due()
{
    save_and_cli();
    auto timer = due_head;
    if (timer)
    {
        due_head = timer.next_due;
        timer.due = false;
    }
    restore_flags();
    return timer;
}

extern(C) void run_timers(void*)
{
    while (true)
    {
        wait_for(-1, () => due_head !is null);
        while (auto timer = take_due())
        {
            if (!timer.active)
                continue;
            if (timer.auto_reload)
                arm(timer);
            else
                timer.active = false;
            timer.callback(timer);
        }
    }
}
