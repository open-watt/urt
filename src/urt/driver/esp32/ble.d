/// Bluetooth LE on ESP32 chips: Espressif's controller over its in-memory HCI, and uRT's own host.
module urt.driver.esp32.ble;

version (ESP32_S2)
    enum uint num_ble = 0;
else version (ESP32_P4)
    enum uint num_ble = 0;
else
    enum uint num_ble = 1;

static if (num_ble > 0):

import urt.driver.ble;
import urt.driver.hci_host;
import urt.time : get_time, MonoTime, msecs;

nothrow @nogc:

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (port || opened || urt_hci_open(&urt_hci_ready) != 0)
        return false;
    opened = true;
    host_start(&send);
    return true;
}

bool ble_hw_starting(uint port)
    => !port && opened && !host_failed && !host_ready;

bool ble_hw_failed(uint port)
    => !port && opened && host_failed;

bool ble_hw_stop(uint port)
    => true;

void ble_hw_close(uint port)
{
    if (port || !opened)
        return;
    host_stop();
    opened = false;
    urt_hci_close();
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    for (; opened && budget; --budget)
    {
        ubyte* packet = urt_hci_take();
        if (!packet)
            break;
        scope(exit) urt_hci_free(packet);
        auto data = cast(const(ubyte)[])packet[2 .. 2 + (packet[0] | packet[1] << 8)];
        while (opened && data.length)
            data = data[host_receive(data) .. $];
    }
    if (opened)
        host_service();
    return opened && !budget;
}

MonoTime ble_hw_service_deadline(uint port)
    => opened ? get_time() + 100.msecs : MonoTime.init;

void ble_hw_poll(uint port)
{
    ble_hw_service(port, 32);
}

mixin HciDriver!(opened, opened);

void ble_hw_set_ready_callback(BLEReadyCallback cb)
{
    ready = cb;
}

uint ble_hw_take_rx_drops(uint port)
    => host_take_rx_drops();


private:

__gshared BLEReadyCallback ready;
__gshared bool opened, servicing;

alias Wake = extern(C) void function() nothrow @nogc;
extern(C) int urt_hci_open(Wake wake);
extern(C) void urt_hci_close();
extern(C) int urt_hci_send(const(ubyte)* packet, uint length);
extern(C) ubyte* urt_hci_take();
extern(C) void urt_hci_free(ubyte* packet);

extern(C) void urt_hci_ready()
{
    if (ready)
        ready();
}

bool send(const(ubyte)[] packet)
    => urt_hci_send(packet.ptr, cast(uint)packet.length) != 0;
