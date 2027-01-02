// The operating system calls of Realtek's WLAN driver, made from outside its tasks while a task waits.
module fixture;

import urt.driver.ameba.osdep;
import urt.driver.ameba.wifi : requests, signal;
import urt.driver.vendor_tasks : request_pass, service_tasks, tasks_due;

nothrow @nogc:

extern(C) void app_init_drivers()
{
}

uint mmio_read(size_t) => 0;

void mmio_write(size_t, uint)
{
}

int main()
{
    request_pass = &signal;
    rtw_init_sema(&semaphore, 0);
    rtw_mutex_init(&mutex);

    // Null handles leave other waits alone.
    start(&wait_for_semaphore);
    void* none;
    rtw_free_sema(&none);
    rtw_mutex_free(&none);
    assert(!requests);
    rtw_up_sema(&semaphore);
    expect_done(1);

    start(&wait_for_semaphore);
    rtw_free_sema(&semaphore);
    assert(!semaphore);
    expect_done(0);

    rtw_mutex_get(&mutex);
    start(&wait_for_mutex);
    rtw_mutex_put(&mutex);
    expect_done(1);

    rtw_mutex_get(&mutex);
    start(&wait_for_mutex);
    rtw_spinlock_free(&mutex);
    assert(!mutex);
    expect_done(0);

    import core.stdc.stdio : printf;
    printf("RTL8720 task calls passed\n");
    return 0;
}


private:

__gshared void* semaphore, mutex;
__gshared task_struct task;
__gshared uint ended, taken;

/// Runs a task until it waits with no timeout.
void start(thread_func_t entry)
{
    ended = taken = requests = 0;
    assert(rtw_create_task(&task, "waiter", 4096, 1, entry, null) && requests);
    while (service_tasks()) {}
    assert(!ended && !tasks_due());
    requests = 0;
}

void expect_done(uint got)
{
    assert(requests, "no pass was requested");
    while (service_tasks()) {}
    assert(ended == 1 && taken == got && !tasks_due());
}

extern(C):

void wait_for_semaphore(void*)
{
    taken = rtw_down_sema(&semaphore);
    ++ended;
}

void wait_for_mutex(void*)
{
    taken = rtw_mutex_get_timeout(&mutex, rtw_max_delay) == 0;
    if (taken)
        rtw_mutex_put(&mutex);
    ++ended;
}

uint CPU_ClkGet(ubyte) => 200_000_000;

void DelayUs(uint)
{
}

void DelayMs(uint)
{
}
