/// Run from a native application task at priority 3 before starting the radio.
module test.driver.bk7258.worker_mutex;

import urt.driver.freertos.vendor_tasks;

nothrow @nogc:

private __gshared Mutex* lock;
private __gshared Semaphore* gate;
private __gshared Semaphore* ready;

private void check(bool ok)
{
    if (!ok)
        assert(0);
}

private extern(C) void owner(void*)
{
    {
        Operation use;
        check(mutex_lock(use.pin(&lock)));
    }
    // No Operation remains pinned. Ownership alone must prevent deletion.
    check(semaphore_signal(ready));
    check(semaphore_wait(gate, 500));
    check(mutex_unlock(lock));
    check(semaphore_signal(ready));
    task_sleep(500);
    check(false);
}

private extern(C) void finish(void* stop)
{
    check(mutex_lock(lock));
    if (stop)
    {
        task_stop(null);
        check(false);
    }
}

void check_worker_mutex()
{
    lock = mutex_create();
    ready = semaphore_create(1);
    gate = semaphore_create(1);
    check(lock && ready && gate);
    auto task = task_create(&owner, "owner", 4096, null, 4);
    auto original = task;
    check(task && semaphore_wait(ready, 500));
    check(!mutex_unlock(lock) && !retire(&lock) && lock);
    check(!task_stop(&task) && task == original);
    check(semaphore_signal(gate) && semaphore_wait(ready, 500));
    check(task_stop(&task) && !task && !task_stop(&original));
    foreach (i; 0 .. 2)
    {
        // Higher priority ensures the worker finishes before we resume.
        task = task_create(&finish, "finish", 4096, i ? lock : null, 4);
        check(task && !task_stop(&task));
        check(mutex_lock(lock) && mutex_unlock(lock));
    }
    check(retire(&lock) && retire(&ready) && retire(&gate));
}
