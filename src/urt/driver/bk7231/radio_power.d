module urt.driver.bk7231.radio_power;

version (BekenRadio):

import urt.driver.irq : irq_critical;

nothrow @nogc:

// power_save_pub.h, PS_BMSG_IOCTL_CMD. This port never requests MCU sleep
// or an AP power state from the vendor task.
private enum Message : ubyte
{
    disable = 1, wake = 4, set_keep = 5, delay_sleep = 6, expire_keep = 7,
    stop_keep = 9, set_wait = 10, expire_wait = 11, send_arp = 17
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

// Each command is queued at most once.
private __gshared Message[Message.expire_wait] pending;
private __gshared uint count;
private __gshared ubyte unsupported;

extern(C) int bmsg_ps_handler_rf_ps_mode_real_wakeup()
{
    power_save_rf_dtim_manual_do_wakeup();
    return 0;
}

extern(C) void bmsg_ps_sender(ubyte command)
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
            foreach (i; 0 .. count)
                if (pending[i] != command)
                    pending[kept++] = pending[i];
            pending[kept++] = cast(Message)command;
            count = kept;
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
            if (unsupported)
                return false;
            if (!count)
                return true;
            command = pending[0];
            --count;
            foreach (j; 0 .. count)
                pending[j] = pending[j + 1];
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
    count = 0;
    unsupported = 0;
}
