module handoff;

import urt.driver.freertos.fibre : co_fibre_data, co_switch;

extern(C) void handoff_to(void* task) nothrow @nogc
{
    co_fibre_data target;
    target.task_handle = task;
    co_switch(&target);
}
