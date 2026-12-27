/// Keeps the radio on for Bluetooth and captures. Realtek's driver turns it off when it has no network of its own.
module urt.driver.ameba.wlan_power;

version (AmebaD)
{
    version (AmebaWlan)
        version = Power;
}
else version (unittest)
    version = Power;

version (Power):

version (AmebaD)
    import urt.driver.ameba.wlan_wpa : adapter;
else
    import urt.driver.ameba.wlan_model : adapter;

nothrow @nogc:
package:

enum RadioUser : ubyte
{
    bluetooth = 1 << 0,
    capture = 1 << 1,
}

/// Returns false, holding nothing, if the radio does not wake.
bool hold_radio(RadioUser user)
{
    users |= user;
    if (rtw_pm_set_ips(adapter(0), IdleMode.stay_on) == 0)
        return true;
    release_radio(user);
    return false;
}

void release_radio(RadioUser user)
{
    users &= ~user;
    // Not the driver's `restore`: it recalls the mode before the last hold, which is `stay_on` after two of them.
    rtw_pm_set_ips(adapter(0), users ? IdleMode.stay_on : IdleMode.turn_off);
}

private:

enum IdleMode : ubyte
{
    stay_on = 0,
    turn_off = 1,       // the driver's default
    restore = 3,
}

__gshared ubyte users;

version (AmebaD)
    extern(C) int rtw_pm_set_ips(ubyte* adapter, ubyte mode);
else
{
    __gshared ubyte mode = IdleMode.turn_off, saved = IdleMode.turn_off;
    __gshared bool idled;       // the radio could have turned off while in use
    __gshared bool stuck;       // the radio does not wake

    // As in the pinned driver's rtw_pwrctrl.o.
    int rtw_pm_set_ips(ubyte*, ubyte wanted)
    {
        if (wanted == IdleMode.restore)
            wanted = saved;
        else
            saved = mode;
        mode = wanted;
        idled |= users && mode != IdleMode.stay_on;
        return stuck && mode == IdleMode.stay_on ? -14 : 0;
    }

    // The driver holds and restores the mode itself around a capture.
    void capture(bool on)
    {
        if (on)
        {
            hold_radio(RadioUser.capture);
            rtw_pm_set_ips(null, IdleMode.stay_on);
        }
        else
        {
            rtw_pm_set_ips(null, IdleMode.restore);
            release_radio(RadioUser.capture);
        }
    }

    unittest
    {
        // Every order in which the two can start and stop.
        foreach (order; 0 .. 1 << 10)
        {
            bool bluetooth, capturing;
            foreach (step; 0 .. 10)
            {
                if (order >> step & 1)
                {
                    capturing = !capturing;
                    capture(capturing);
                }
                else
                {
                    bluetooth = !bluetooth;
                    if (bluetooth)
                        assert(hold_radio(RadioUser.bluetooth));
                    else
                        release_radio(RadioUser.bluetooth);
                }
                assert(!idled && (mode == IdleMode.stay_on) == (bluetooth || capturing));
            }
            if (capturing)
                capture(false);
            if (bluetooth)
                release_radio(RadioUser.bluetooth);
            assert(!idled && mode == IdleMode.turn_off);
        }

        // A hold that fails leaves the others in place, and nothing behind.
        stuck = true;
        assert(!hold_radio(RadioUser.capture) && !users && mode == IdleMode.turn_off);
        stuck = false;
        assert(hold_radio(RadioUser.bluetooth));
        stuck = true;
        assert(!hold_radio(RadioUser.capture) && users == RadioUser.bluetooth && mode == IdleMode.stay_on);
        stuck = false;
        release_radio(RadioUser.bluetooth);
        assert(!idled && mode == IdleMode.turn_off);
    }
}
