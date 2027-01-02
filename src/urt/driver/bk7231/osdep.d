/// What Beken's radio library expects from its RTOS and SDK, on uRT.
///
/// SDK task priorities count down from 9. Fibre priorities count up.
/// Blocking is permitted only in a scheduled fibre with IRQ and FIQ enabled.
/// Masked callers and handlers get a single nonblocking queue attempt.
/// The exception is an endless semaphore wait outside a fibre, which lets
/// interrupts in between attempts.
/// Only UINT_MAX waits forever. Finite waits truncate to 2 ms SDK ticks
/// and saturate at the largest even signed millisecond count.
module urt.driver.bk7231.osdep;

version (BekenNative):

import ldc.attributes : target;
import urt.driver.bk7231.irq : irq_restore_mask, irq_save_mask;
import urt.driver.bk7231.reset : chip_reset;
import urt.driver.bk7231.uart : uart_hw_close, uart_hw_tx_done;
import urt.driver.irq : irq_critical, irq_handler_set, irq_line_disable, irq_line_enable;
import urt.driver.reset : ResetMark, reset_record_mark;
import urt.driver.timer_queue : TimerQueue;
import urt.driver.vendor_tasks;
import urt.mem.alloc : alloc;
import urt.time : MonoTime, getTime, msecs, usecs;

nothrow @nogc:

package:

MonoTime radio_deadline()
{
    auto guard = irq_critical();
    return queue.front ? MonoTime(queue.deadline) : MonoTime.init;
}

void service_radio_timer(MonoTime now)
{
    Callback callback;
    Tick tick;
    void* left;
    void* right;
    {
        auto guard = irq_critical();
        auto node = queue.pop_due(now.ticks);
        if (!node)
            return;
        if (node.periodic)
        {
            tick = node.periodic.callback;
            left = node.periodic.argument;
            node.deadline = (now + msecs(node.period)).ticks;
            queue.insert(*node);
        }
        else
        {
            node.deadline = 0;
            callback = node.owner.callback;
            left = node.owner.left;
            right = node.owner.right;
        }
    }
    if (tick)
        tick(left);
    else
        callback(left, right);
}

void cancel_radio_timers()
{
    auto guard = irq_critical();
    foreach (ref node; nodes)
    {
        if (node.periodic)
            continue;
        queue.remove(node);
        node.deadline = 0;
    }
}

// These two lines use native handlers instead of intc_service_register.
// Preserve the SDK's order relative to MAC events (intc_pub.h).
void controller_priorities()
{
    priorities[29] = 13;
    priorities[30] = 8;
}

// Smaller priority numbers go first when multiple MAC events are pending.
uint first_fiq(uint pending)
{
    import core.bitop : bsf;

    uint first = bsf(pending);
    for (pending &= pending - 1; pending; pending &= pending - 1)
    {
        uint next = bsf(pending);
        if (priorities[next] < priorities[first])
            first = next;
    }
    return first;
}

// saradc_open enables IRQ11 itself. During synchronous RF calibration
// the library polls the FIFO, so the ISR must leave its samples alone.
// saradc_close disables the source. Subsequent temperature conversions
// enable it again and use the ordinary interrupt handler.
void calibration_polling(bool active)
{
    auto guard = irq_critical();
    irq_line_disable(adc);
    polling_adc = active;
}

bool service_power()
{
    foreach (i; 0 .. power_requests.length)
    {
        Message command;
        {
            auto guard = irq_critical();
            if (unsupported)
                return false;
            if (!power_count)
                return true;
            command = power_requests[0];
            --power_count;
            foreach (j; 0 .. power_count)
                power_requests[j] = power_requests[j + 1];
        }
        switch (command)
        {
            case Message.disable:
                power_save_rf_dtim_manual_do_wakeup();
                power_save_dtim_disable();
                break;
            case Message.wake: power_save_rf_dtim_manual_do_wakeup(); break;
            case Message.set_keep: power_save_keep_timer_set(); break;
            case Message.expire_keep: power_save_keep_timer_real_handler(); break;
            case Message.stop_keep: power_save_keep_timer_stop(); break;
            case Message.set_wait: power_save_wait_timer_start(); break;
            case Message.expire_wait: power_save_wait_timer_real_handler(); break;
            default: return false;
        }
    }
    return true;
}

void clear_power()
{
    auto guard = irq_critical();
    power_count = 0;
    unsupported = 0;
}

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

// The BK7238 fake clock uses 2 ms ticks, independent of OS tick settings.
ulong fclk_get_tick()
{
    import urt.driver.bk7231.timer : mtime_freq_hz, mtime_read;

    return mtime_read() / (mtime_freq_hz / 500);
}

int rtos_init_oneshot_timer(Timer* timer, uint ms, Callback callback, void* left, void* right)
{
    if (!timer || !callback || !ms)
        return -1;
    auto guard = irq_critical();
    Node* slot;
    foreach (ref node; nodes)
    {
        if (node.owner == timer)
            return -1;
        if (!node.owner && !node.periodic)
            slot = &node;
    }
    if (!slot)
        return -1;
    slot.owner = timer;
    slot.period = ms;
    *timer = Timer(slot, callback, left, right, 0, 0xBABA_7231);
    return 0;
}

int rtos_init_timer(Periodic* timer, uint ms, Tick callback, void* argument)
{
    if (!timer || !callback || !ms)
        return -1;
    auto guard = irq_critical();
    Node* slot;
    foreach (ref node; nodes)
    {
        if (node.periodic == timer)
            return -1;
        if (!node.owner && !node.periodic)
            slot = &node;
    }
    if (!slot)
        return -1;
    slot.periodic = timer;
    slot.period = ms;
    *timer = Periodic(slot, callback, argument, 0);
    return 0;
}

int rtos_start_timer(Periodic* timer) => start(timer);
int rtos_reload_timer(Periodic* timer) => start(timer);
int rtos_stop_timer(Periodic* timer) => stop(timer);
int rtos_deinit_timer(Periodic* timer) => deinit(timer);
ubyte rtos_is_timer_running(Periodic* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle && timer.handle.deadline;
}

int rtos_start_oneshot_timer(Timer* timer) => start(timer);
int rtos_stop_oneshot_timer(Timer* timer) => stop(timer);
int rtos_deinit_oneshot_timer(Timer* timer) => deinit(timer);

int rtos_oneshot_reload_timer(Timer* timer)
    => rtos_start_oneshot_timer(timer);

bool rtos_is_oneshot_timer_init(Timer* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle;
}

bool rtos_is_oneshot_timer_running(Timer* timer)
{
    auto guard = irq_critical();
    return timer && timer.handle && timer.handle.deadline;
}

// Timer 5 is the last 32 kHz counter. I2C owns 3 and 4. Preserve the
// shared prescaler and use the existing uRT interrupt dispatcher.
uint bk_timer_ctrl(uint command, void* argument)
{
    import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;

    enum enable = 0x0e340001, disable = enable + 1, configure = enable + 2;
    if (!argument)
        return 1;
    auto guard = irq_critical();
    if (command == configure)
    {
        auto p = cast(TimerParameters*)argument;
        if (p.channel != 5 || p.divisor != 1 || !p.handler ||
            p.milliseconds > uint.max / (slow_timer_hz / 1000))
            return 1;
        keep = *p;
        return 0;
    }
    if (*cast(uint*)argument != 5)
        return 1;
    if (command == disable)
    {
        enabled = false;
        slow_timer_set_oneshot(2, 0, null);
        return 0;
    }
    if (command != enable || !keep.handler || !keep.milliseconds)
        return 1;
    enabled = true;
    slow_timer_set_oneshot(2, keep.milliseconds * (slow_timer_hz / 1000), &expire);
    return 0;
}

uint platform_is_in_interrupt_context()
    => interrupt();

// arch.h saves the two bits independently. A nonzero result means the
// caller must leave this class masked when it exits the critical section.
uint portDISABLE_IRQ() => mask_irq!0x80();
uint portDISABLE_FIQ() => mask_irq!0x40();
void portENABLE_IRQ() { unmask_irq!0x80(); }
void portENABLE_FIQ() { unmask_irq!0x40(); }

void intc_service_register(ubyte line, ubyte priority, Handler handler)
{
    // Only SARADC and radio FIQs belong to the SDK. In particular the
    // console owns the general DMA IRQ even when Wi-Fi is running.
    if ((line != 11 && line < 16) || line >= handlers.length || !handler)
        return;
    const fiq = portDISABLE_FIQ();
    const irq = portDISABLE_IRQ();
    scope (exit)
    {
        if (!fiq)
            portENABLE_FIQ();
        if (!irq)
            portENABLE_IRQ();
    }
    if (handlers[line])
        return;
    auto previous = irq_handler_set(line, &dispatch);
    if (previous)
    {
        irq_handler_set(line, previous);
        return;
    }
    handlers[line] = handler;
    priorities[line] = priority;
    // The vendor intc_init normally unmasks the modem and MAC together.
    // Enable each line only once its handler has been published.
    if (line >= 16 && line <= 22)
        irq_line_enable(line);
}

void intc_spurious()
{
    assert(0, "Unexpected radio interrupt");
}

int bmsg_ps_handler_rf_ps_mode_real_wakeup()
{
    power_save_rf_dtim_manual_do_wakeup();
    return 0;
}

void bmsg_ps_sender(ubyte command)
{
    // app.c only uses delay_sleep without low-voltage power save. A missed beacon
    // requests an ARP keepalive from the vendor IP stack, which is not present.
    if (command == Message.delay_sleep || command == Message.send_arp)
        return;
    {
        auto guard = irq_critical();
        if (command < Message.min || command > Message.expire_wait)
            unsupported = command ? command : ubyte.max;
        else
        {
            // Commands request a state, so only the order of the latest requests matters.
            uint kept;
            foreach (i; 0 .. power_count)
                if (power_requests[i] != command)
                    power_requests[kept++] = power_requests[i];
            power_requests[kept++] = cast(Message)command;
            power_count = kept;
        }
    }
    __wrap_app_set_sema();
}

// The production port has no manufacturing test session. Never transmit
// a continuous test waveform in response to a temperature callback.
__gshared uint g_rxsens_start;
__gshared uint gtest_mode;
__gshared uint g_single_carrier;
uint get_ate_mode_state() => 0;
uint evm_via_mac_is_start() => 0;
int do_evm(void*, int, int, char**) => -1;
void evm_via_mac_evt(int)
{
    assert(0, "Unexpected factory EVM event");
}

// The vendor names the first serial port UART1. The low-power path
// consults it even when logging is redirected to the uRT console.
__gshared int uart_print_port = 1;

uint uart_wait_tx_over()
{
    immutable until = getTime() + msecs(250);
    while (!uart_hw_tx_done(0) || !uart_hw_tx_done(1))
        if (getTime() >= until)
            break;
    return 0;
}

void uart1_exit()
{
    uart_hw_close(0);
}

// The only caller is recovery from a failed power-save wake. Use the
// native watchdog path because uRT owns the watchdog device.
noreturn bk_misc_update_set_type(uint cause)
{
    reset_record_mark(cause == 1 ? ResetMark.deliberate : ResetMark.crashed);
    chip_reset();
}

// The RF PLL sequence in ble_ctrl requires three 100 us settling delays.
// Timer0 keeps counting while calibration masks interrupts.
void Delay_us(int microseconds)
{
    if (microseconds <= 0)
        return;
    immutable until = getTime() + usecs(microseconds);
    while (getTime() < until)
    {}
}


private:

void __wrap_app_set_sema();

void power_save_rf_dtim_manual_do_wakeup();
int power_save_dtim_disable();
void power_save_keep_timer_set();
void power_save_keep_timer_real_handler();
void power_save_keep_timer_stop();
void power_save_wait_timer_start();
void power_save_wait_timer_real_handler();

extern(D):

enum ok = 0, failed = -1, timeout_error = -6722;
__gshared uint suspended;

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

// beken2_timer_t in the BK7238 SDK has a state word before the magic.
// Timer callbacks run with the MAC service, outside the interrupt guard.
alias Callback = extern(C) void function(void*, void*) nothrow @nogc;

struct Timer
{
    Node* handle;
    Callback callback;
    void* left;
    void* right;
    uint state;
    uint magic;
}

static assert(Timer.sizeof == 24 && Timer.magic.offsetof == 20);

alias Tick = extern(C) void function(void*) nothrow @nogc;

struct Periodic
{
    Node* handle;
    Tick callback;
    void* argument;
    uint state;
}

static assert(Periodic.sizeof == 16 && Periodic.state.offsetof == 12);

struct Node
{
    Node* next;
    Timer* owner;
    Periodic* periodic;
    ulong deadline;
    uint period;
}

// Power save owns the wait, keep and trigger timers. Temperature sampling
// owns the periodic timer and survives a close/reopen of the MAC.
__gshared Node[4] nodes;
__gshared TimerQueue!Node queue;

int start(T)(T* timer)
{
    {
        auto guard = irq_critical();
        if (!timer || !timer.handle)
            return -1;
        auto node = timer.handle;
        queue.remove(*node);
        node.deadline = (getTime() + msecs(node.period)).ticks;
        queue.insert(*node);
    }
    __wrap_app_set_sema();
    return 0;
}

int stop(T)(T* timer)
{
    auto guard = irq_critical();
    if (!timer || !timer.handle)
        return -1;
    queue.remove(*timer.handle);
    timer.handle.deadline = 0;
    return 0;
}

int deinit(T)(T* timer)
{
    auto guard = irq_critical();
    if (!timer || !timer.handle)
        return -1;
    queue.remove(*timer.handle);
    *timer.handle = Node.init;
    timer.handle = null;
    timer.state = 2;
    return 0;
}

alias TimerHandler = extern(C) void function(ubyte) nothrow @nogc;
struct TimerParameters
{
    ubyte channel, divisor;
    uint milliseconds;
    TimerHandler handler;
}

__gshared TimerParameters keep;
__gshared bool enabled;

void expire(uint timer)
{
    import urt.driver.bk7231.timer : slow_timer_hz, slow_timer_set_oneshot;

    {
        auto guard = irq_critical();
        if (!enabled)
            return;
        slow_timer_set_oneshot(timer, keep.milliseconds * (slow_timer_hz / 1000), &expire);
    }
    keep.handler(5);
}

enum adc = 11;
__gshared bool polling_adc;

alias Handler = extern(C) void function() nothrow @nogc;
__gshared Handler[32] handlers;
__gshared ubyte[32] priorities;

void dispatch(uint line)
{
    if (line == adc && polling_adc)
    {
        auto guard = irq_critical();
        irq_line_disable(line);
        return;
    }
    handlers[line]();
}

@target("no-thumb-mode")
pragma(inline, false)
uint mask_irq(uint bit)()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr) : : "memory"; }
    asm @nogc nothrow { "msr cpsr_c, %0" :: "r" (cpsr | bit) : "memory"; }
    return cpsr & bit;
}

@target("no-thumb-mode")
pragma(inline, false)
void unmask_irq(uint bit)()
{
    uint cpsr;
    asm @nogc nothrow { "mrs %0, cpsr" : "=r" (cpsr) : : "memory"; }
    asm @nogc nothrow { "msr cpsr_c, %0" :: "r" (cpsr & ~bit) : "memory"; }
}

// power_save_pub.h, PS_BMSG_IOCTL_CMD. This port never requests MCU sleep
// or an AP power state from the vendor task.
enum Message : ubyte
{
    disable = 1, wake = 4, set_keep = 5, delay_sleep = 6, expire_keep = 7,
    stop_keep = 9, set_wait = 10, expire_wait = 11, send_arp = 17
}

// Each command is queued at most once.
__gshared Message[Message.expire_wait] power_requests;
__gshared uint power_count;
__gshared ubyte unsupported;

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

unittest
{
    static extern(C) void fire(void* left, void* right)
    {
        auto timer = cast(Timer*)left;
        auto hits = cast(uint*)right;
        assert(!rtos_is_oneshot_timer_running(timer));
        ++*hits;
        if (*hits == 1)
            assert(rtos_start_oneshot_timer(timer) == 0);
        else
            assert(rtos_deinit_oneshot_timer(timer) == 0);
    }

    Timer a, b;
    uint hits;
    assert(rtos_init_oneshot_timer(&a, 10, &fire, &a, &hits) == 0);
    assert(rtos_init_oneshot_timer(&b, 1000, &fire, &b, &hits) == 0);
    assert(rtos_start_oneshot_timer(&b) == 0);
    immutable later = radio_deadline();
    assert(rtos_start_oneshot_timer(&a) == 0);
    immutable first = radio_deadline();
    assert(first < later);
    service_radio_timer(MonoTime(first.ticks - 1));
    assert(!hits);
    service_radio_timer(first);
    assert(hits == 1 && rtos_is_oneshot_timer_running(&a));
    service_radio_timer(radio_deadline());
    assert(hits == 2 && !rtos_is_oneshot_timer_init(&a));
    assert(radio_deadline() == later);
    cancel_radio_timers();
    service_radio_timer(later);
    assert(hits == 2 && !radio_deadline());
    assert(rtos_deinit_oneshot_timer(&b) == 0);

    static extern(C) void sample(void* argument)
    {
        ++*cast(uint*)argument;
    }
    Periodic sensor;
    assert(rtos_init_timer(&sensor, 20, &sample, &hits) == 0);
    assert(rtos_start_timer(&sensor) == 0);
    immutable deadline = radio_deadline();
    service_radio_timer(deadline);
    assert(hits == 3 && radio_deadline() == deadline + msecs(20));
    service_radio_timer(radio_deadline());
    assert(hits == 4 && rtos_is_timer_running(&sensor));
    assert(rtos_stop_timer(&sensor) == 0 && !radio_deadline());
    assert(rtos_reload_timer(&sensor) == 0);
    assert(rtos_deinit_timer(&sensor) == 0 && !radio_deadline());
}
