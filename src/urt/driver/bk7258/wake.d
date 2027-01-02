/// How an interrupt or the main loop asks for a pass of the vendor's tasks, which any open radio can run.
module urt.driver.bk7258.wake;

import urt.driver.vendor_tasks : request_pass;

nothrow @nogc:
package:

enum Radio : ubyte { wifi, bluetooth, wpan }

alias Wake = void function() nothrow @nogc;

/// `wake` may run in an interrupt. Null for a radio that is closed.
void set_wake(Radio radio, Wake wake)
{
    wakes[radio] = wake;
    request_pass = &wake_radios;
}

void wake_radios()
{
    foreach (wake; wakes)
        if (wake)
            wake();
}


private:

__gshared Wake[Radio.max + 1] wakes;
