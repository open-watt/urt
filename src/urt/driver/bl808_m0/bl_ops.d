/// libwifi.a OS abstraction shim.
///
/// The vendor LMAC blob (libwifi.a) routes every OS-flavoured call through
/// a single function-pointer table, g_bl_ops_funcs. Layout must match
/// include/bl_os_adapter/bl_os_adapter.h: the blob indexes it by offset.
///
/// wifi_main runs as a vendor task. The main loop also issues LMAC commands
/// and waits for them here, so its waits keep the vendor task running.

module urt.driver.bl808_m0.bl_ops;

import urt.attribute : section;
import urt.atomic : MemoryOrder, atomicLoad, atomicStore;

version (BL808_M0):

import urt.driver.bl618.timer : mtime_freq_hz, mtime_read;
import urt.driver.bl_common.uart : uart0_hw_puts;
import urt.driver.bl618.irq : clic_irq_tail, ClicFrame;
import urt.driver.irq : irq_global_disable, irq_global_set;
import urt.driver.vendor_tasks;
import urt.mem.alloc : alloc, free;

nothrow @nogc:


alias WifiReadyHandler = void function() nothrow @nogc;

void wifi_set_ready_callback(WifiReadyHandler cb)
{
    atomicStore!(MemoryOrder.seq)(_wifi_ready_callback_bits, cast(size_t)cb);
    if (cb !is null)
        cb();
}

__gshared uint trial_ready;
__gshared bool trial_called;

void wifi_signal_ready()
{
    ++trial_ready;
    trial_called = true;
    auto cb = cast(WifiReadyHandler)atomicLoad!(MemoryOrder.seq)(_wifi_ready_callback_bits);
    if (cb !is null)
        cb();
}

extern (C):

struct bl_ops_funcs_t
{
    int _version = 1;
    void function(const(char)*, ...) _printf = &bl_ops_printf;
    void function(const(char)*) _puts = &bl_ops_puts;
    void function(const(char)*, int, const(char)*, const(char)*) _assert = &bl_ops_assert;
    Unused _init = &unused;
    uint function() _enter_critical = &bl_ops_enter_critical;
    void function(uint) _exit_critical = &bl_ops_exit_critical;
    Unused[2] _sleeps = &unused;
    Semaphore* function() _event_group_create = &bl_ops_event_group_create;
    void function(Semaphore*) _event_group_delete = &bl_ops_event_group_delete;
    uint function(Semaphore*, uint) _event_group_send = &bl_ops_event_group_send;
    uint function(Semaphore*, uint, int, int, uint) _event_group_wait = &bl_ops_event_group_wait;
    Unused[4] _events_and_tasks = &unused;
    Task* function() _task_get_current_task = &bl_ops_task_get_current;
    Unused _task_notify_create = &unused;
    void function(Task*) _task_notify = &bl_ops_task_notify;
    void function(Task*, uint) _task_wait = &bl_ops_task_wait;
    Unused[16] _locks_irqs_works_timers_semaphores = &unused;
    Mutex* function() _mutex_create = &bl_ops_mutex_create;
    Unused _mutex_delete = &unused;
    int function(Mutex*) _mutex_lock = &bl_ops_mutex_lock;
    int function(Mutex*) _mutex_unlock = &bl_ops_mutex_unlock;
    Unused[5] _queues = &unused;
    void* function(uint) _malloc = &bl_ops_malloc;
    void function(void*) _free = &bl_ops_free;
    Unused _zalloc = &unused;
    ulong function() _get_time_ms = &bl_ops_get_time_ms;
    uint function() _get_tick = &bl_ops_get_tick;
    void function(uint, const(char)*, const(char)*, int, const(char)*, ...) _log_write = &bl_ops_log_write;
    Unused[5] _isrs_and_timeouts = &unused;
}

static assert(bl_ops_funcs_t._task_get_current_task.offsetof == 0x44);
static assert(bl_ops_funcs_t._mutex_create.offsetof == 0x94);
static assert(bl_ops_funcs_t._malloc.offsetof == 0xb8);
static assert(bl_ops_funcs_t._log_write.offsetof == 0xcc);
static assert(bl_ops_funcs_t.sizeof == 0xe4);

@section(".sram_data.wifi") __gshared bl_ops_funcs_t g_bl_ops_funcs;

// bl_shim.c formats the variadic calls.
void bl_ops_printf(const(char)* fmt, ...);
void bl_ops_log_write(uint level, const(char)* tag, const(char)* file, int line, const(char)* fmt, ...);

void wifi_firmware_log(int level, const(char)* text, size_t length)
{
    import urt.log;
    import urt.string : trim;

    // Even its warnings come several times a second while all is well.
    enum int level_info = 2, level_error = 4;
    Severity severity = level < level_info ? Severity.trace : level < level_error ? Severity.debug_ : Severity.error;

    const(char)[] line = text[0 .. length].trim;
    if (!line.length)
        return;

    // The log cannot be used from an interrupt handler or a critical section.
    bool enabled = irq_global_disable();
    irq_global_set(enabled);
    if (enabled)
        write_log(severity, "wifi", null, line);
    else if (severity == Severity.error)
    {
        uart0_hw_puts(line);
        uart0_hw_puts("\n");
    }
}

// The firmware's own version prints and then spins until the watchdog fires.
// Where the processor is, if a start takes over a second.
__gshared ulong trial_since;
__gshared uint trial_shown;
__gshared typeof(clic_irq_tail) trial_next_tail;

extern(C) void trial_tail(ClicFrame* frame) nothrow @nogc
{
    if (trial_since && trial_shown < 2 && mtime_read() - trial_since > mtime_freq_hz)
    {
        trial_since = mtime_read();
        ++trial_shown;
        uint sp;
        asm nothrow @nogc { "csrr %0, mscratch" : "=r" (sp); }
        uint[3] place = [frame.mepc, frame.x[0], sp];
        trial_words('P', place[]);
        uint found;
        foreach (i; 0 .. 400)
        {
            const word = (cast(uint*)cast(size_t)sp)[i];
            if (word >= 0x5800_0000 && word < 0x5820_0000)
            {
                trial_words('S', [i, word]);
                if (++found == 16)
                    break;
            }
        }
        trial_state();
        trial_state();    // the console can lose bytes
    }
    if (trial_next_tail)
        trial_next_tail(frame);
}

extern(C) extern __gshared uint[8] ke_env;
extern(C) extern __gshared uint[8] ipc_emb_env;
__gshared Task* trial_task;

void trial_dump(uint number, const(void)* from, uint count) nothrow @nogc
{
    import core.volatile : volatileLoad;
    uint[9] line = void;
    for (uint i = 0; i < count; i += 8)
    {
        line[0] = number << 16 | i;
        foreach (j; 0 .. 8)
            line[j + 1] = volatileLoad(cast(uint*)from + i + j);
        trial_words('P', line[]);
    }
}

void trial_state() nothrow @nogc
{
    import urt.driver.bl808_m0.wifi : trial_hw;
    trial_dump(1, cast(void*)0x2480_0000, 8);       // messages, our side
    trial_dump(2, cast(void*)0x2480_0100, 8);       // messages, the library's side
    trial_dump(3, cast(void*)0x2491_0000, 24);      // interrupt sources
    trial_dump(4, cast(void*)(0xE080_1000 + 70 * 4), 1);
    trial_dump(5, cast(void*)(0xE080_1000 + 79 * 4), 1);
    trial_dump(6, ke_env.ptr, 8);
    trial_dump(7, ipc_emb_env.ptr, 8);
    trial_dump(8, trial_hw(), 16);
    const command = (cast(uint*)trial_hw())[1 .. 10];
    foreach (word; command)
        if (word >= 0x2200_0000 && word < 0x6300_0000 && (word < 0x5800_0000 || word >= 0x6200_0000) && !(word & 3))
            trial_dump(9, cast(void*)cast(size_t)word, 8);
    if (!trial_task)
        return;
    trial_dump(10, trial_task, 16);
    auto stack = cast(uint*)cast(void*)trial_task.waiting;
    if (!stack)
        return;
    trial_dump(11, stack, 16);
    uint found;
    foreach (uint i; 0 .. 400)
        if (stack[i] >= 0x5800_0000 && stack[i] < 0x5820_0000)
        {
            uint[2] line = [0xF000_0000 | i, stack[i]];
            trial_words('S', line[]);
            if (++found == 24)
                break;
        }
}

void trial_words(char kind, scope const(uint)[] words) nothrow @nogc
{
    char[1] k = kind;
    uart0_hw_puts("~");
    uart0_hw_puts(k[]);
    foreach (w; words)
    {
        char[9] text = void;
        text[0] = ' ';
        foreach (i; 0 .. 8)
            text[8 - i] = "0123456789abcdef"[w >> i * 4 & 15];
        uart0_hw_puts(text[]);
    }
    uart0_hw_puts("\n");
}

void trial_mark(char stage, uint number = 0)
{
    import core.volatile : volatileLoad;
    char[32] line = void;
    size_t n;
    void hex(uint v, uint digits)
    {
        foreach_reverse (i; 0 .. digits)
            line[n++] = "0123456789abcdef"[v >> i * 4 & 15];
    }
    line[n++] = '~';
    line[n++] = stage;
    hex(number, 2);
    line[n++] = ':';
    hex(volatileLoad(cast(uint*)0x24B0_0038), 4);       // states of the MAC: now, and wanted
    line[n++] = ':';
    hex(volatileLoad(cast(uint*)0x24B0_8050), 2);       // soft reset
    line[n++] = '\n';
    uart0_hw_puts(line[0 .. n]);
}

void __wrap_assert_err(const(char)* condition, const(char)* file, int line)
{
    bl_ops_assert(file, line, null, condition);
}

void bl_ops_free(void* p)
{
    if (p !is null)
        free(p[0 .. 1]);
}


private:

shared size_t _wifi_ready_callback_bits;

alias Unused = void function();

// Neither libwifi.a nor the vendor host code calls these entries.
void unused()
{
    assert(false, "unimplemented Wi-Fi OS call");
}

void bl_ops_puts(const(char)* s)
{
    import urt.mem : strlen;
    wifi_firmware_log(2, s, strlen(s));
}

size_t safe_cstr(const(char)* s) nothrow @nogc
{
    if (s is null)
        return 0;
    size_t addr = cast(size_t)s;
    // M0 valid: flash 0x58000000+, OCRAM 0x22000000+/0x40000000+, TCM 0x6202F000+
    bool in_range = (addr >= 0x22000000 && addr < 0x80000000);
    if (!in_range)
        return 0;
    ubyte first = cast(ubyte)s[0];
    if (first < 0x20 || first > 0x7E)
        return 0;
    size_t n = 0;
    while (n < 256 && s[n] != 0)
        ++n;
    return n;
}

void bl_ops_assert(const(char)* file, int line, const(char)* func, const(char)* expr)
{
    import urt.io : writef;
    uart0_hw_puts("\n*** BLOB ASSERT: ");
    print_strarg("file", file);
    writef(":{0} ", line);
    print_strarg("func", func);
    print_strarg("expr", expr);
    uart0_hw_puts(" ***\n");
    assert(false, "blob assert");
}

void print_strarg(string label, const(char)* s) nothrow @nogc
{
    import urt.io : writef;
    size_t n = safe_cstr(s);
    if (n > 0)
        uart0_hw_puts(s[0 .. n]);
    else
        writef("<{0}={1,08X} bogus>", label, cast(uint)cast(size_t)s);
}

uint bl_ops_enter_critical() => irq_global_disable();

void bl_ops_exit_critical(uint enabled)
{
    irq_global_set(enabled != 0);
}

// The blob compares ticks against constants such as 30000, so a tick is 1 ms.
ulong bl_ops_get_time_ms() => mtime_read() / (mtime_freq_hz / 1000);
uint bl_ops_get_tick() => cast(uint)bl_ops_get_time_ms();

// Only the CPU touches these: firmware messages and timers, and host commands.
void* bl_ops_malloc(uint size) => alloc(size, uint.sizeof).ptr;

// The host code waits only for the single completion bit of a command.
Semaphore* bl_ops_event_group_create() => alloc!Semaphore(Semaphore(1, 0));

void bl_ops_event_group_delete(Semaphore* done)
{
    free(done);
}

uint bl_ops_event_group_send(Semaphore* done, uint bits)
{
    semaphore_signal(done);
    wifi_signal_ready();
    return bits;
}

uint bl_ops_event_group_wait(Semaphore* done, uint bits, int, int, uint)
{
    if (in_task())
        semaphore_wait(done, -1);
    else while (!semaphore_wait(done, 0))
        service_tasks();
    return bits;
}

Task* bl_ops_task_get_current() => current_task();

void bl_ops_task_notify(Task* task)
{
    task_notify(task);
    wifi_signal_ready();
}

void bl_ops_task_wait(Task*, uint)
{
    task_take_notifications(-1);
}

Mutex* bl_ops_mutex_create() => alloc!Mutex();
int bl_ops_mutex_lock(Mutex* mutex) => mutex_lock(mutex) ? 0 : -1;

int bl_ops_mutex_unlock(Mutex* mutex)
{
    mutex_unlock(mutex);
    return 0;
}
