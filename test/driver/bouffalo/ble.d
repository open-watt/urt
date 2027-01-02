// The BL618 and BL808 Bluetooth drivers over a model of their controller, called as OpenWatt calls them.
module fixture;

import model.bluetooth : requests;
import urt.driver.ble;
import urt.driver.posix.alloc : exhausted;
import urt.time : get_time, MonoTime, msecs;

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
    BLEConfig config;
    assert(ble_hw_open(0, config));
    ble_hw_set_ready_callback(() { woken = true; });
    ble_hw_set_conn_callback(0, (BLE, BLEConn conn, bool connected, BLEError) {
        assert(connected);
        link = conn;
    });
    run_until(() => !ble_hw_starting(0));
    assert(!ble_hw_failed(0));
    const ubyte[6] peer = [0xc0, 1, 2, 3, 4, 5];
    BLEConnConfig timing;
    assert(ble_hw_connect(0, peer, BLEAddrType.random_static, timing));
    run_until(() => link.is_valid && !woken);
    assert(requests == 1 && !due);

    // The host has no memory for the packet, and no timeout or controller to bring the driver back.
    exhausted = true;
    assert(ble_hw_gatt_read(0, link, 7));
    assert(woken && requests == 1);
    step();
    assert(!woken && due && requests == 1);
    exhausted = false;
    passes = 0;
    run_until(() => requests == 2);
    assert(passes == 1);

    import core.stdc.stdio : printf;
    printf("Bluetooth retry passed\n");
    return 0;
}


private:

__gshared bool woken;
__gshared uint passes;
__gshared MonoTime due;
__gshared BLEConn link;

/// Runs the driver when it has asked for that, or at the deadline it gave after the last pass.
void step()
{
    if (!woken && !(due && get_time() >= due))
        return;
    ++passes;
    woken = false;
    if (ble_hw_service(0, 32))
        woken = true;
    due = ble_hw_service_deadline(0);
}

void run_until(bool function() nothrow @nogc done)
{
    for (const begun = get_time(); !done();)
    {
        assert(get_time() - begun < 5000.msecs, "the driver is stuck");
        step();
    }
}
