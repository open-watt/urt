// The radio tasks, of which only the Bluetooth controller's ever runs.
module urt.driver.bl618.wifi_rtos;

import model.bluetooth : answer;
import urt.time : MonoTime;

nothrow @nogc:

enum Radio : ubyte
{
    wifi,
    ble,
    wpan,
}

void set_wake(Radio radio, void function() nothrow @nogc callback)
{
    wakes[radio] = callback;
    wake(radio);
}

void wake(Radio radio)
{
    if (wakes[radio])
        wakes[radio]();
}

bool service_radio_tasks() => answer();

MonoTime radio_tasks_deadline() => MonoTime.init;

MonoTime earliest(MonoTime a, MonoTime b)
    => !a || (b && b < a) ? b : a;


private:

alias Callback = void function() nothrow @nogc;
__gshared Callback[Radio.max + 1] wakes;
