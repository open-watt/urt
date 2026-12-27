module urt.driver.bk7231.radio_power;

version (BK7238Radio):

import urt.driver.irq : irq_critical;

nothrow @nogc:

// power_save_pub.h, PS_BMSG_IOCTL_CMD. This port never requests MCU sleep,
// firmware ARP keepalive or an AP power state from the vendor task.
private enum Message : ubyte
{
    disable = 1, wake = 4, set_keep = 5, delay_sleep = 6, expire_keep = 7,
    stop_keep = 9, set_wait = 10, expire_wait = 11
}

private extern(C)
{
    void __wrap_app_set_sema();
    void power_save_rf_dtim_manual_do_wakeup();
    int power_save_dtim_disable();
    void power_save_keep_timer_set();
    void power_save_keep_timer_real_handler();
    void power_save_keep_timer_stop();
    void power_save_wait_timer_start();
    void power_save_wait_timer_real_handler();
}

private __gshared Message[16] pending;
private __gshared uint head, count;
private __gshared bool overflow;

extern(C) int bmsg_ps_handler_rf_ps_mode_real_wakeup()
{
    power_save_rf_dtim_manual_do_wakeup();
    return 0;
}

extern(C) void bmsg_ps_sender(ubyte command)
{
    // app.c only uses this notification without low-voltage power save.
    if (command == Message.delay_sleep)
        return;
    {
        auto guard = irq_critical();
        if (count == pending.length)
            overflow = true;
        else
        {
            pending[(head + count) % pending.length] = cast(Message)command;
            ++count;
        }
    }
    __wrap_app_set_sema();
}

package bool service_power()
{
    foreach (i; 0 .. pending.length)
    {
        Message command;
        {
            auto guard = irq_critical();
            if (overflow)
                return false;
            if (!count)
                return true;
            command = pending[head];
            head = (head + 1) % pending.length;
            --count;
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

package void clear_power()
{
    auto guard = irq_critical();
    head = count = 0;
    overflow = false;
}
