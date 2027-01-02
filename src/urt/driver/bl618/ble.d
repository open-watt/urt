/// Bluetooth LE on BL618. The vendor controller runs beside Wi-Fi on the same radio tasks.
module urt.driver.bl618.ble;

version (BL618Ble):

import urt.driver.ble;
import urt.driver.bl618.ble_port : controller_ready, controller_send, start_controller;
import urt.driver.bl618.wifi_probe : radio_ready, start_radio;
import urt.driver.bl618.wifi_rtos : earliest, Radio, radio_tasks_deadline, service_radio_tasks, set_wake, wake;
import urt.driver.hci_host;
import urt.log : log_error;
import urt.time : get_time, MonoTime, seconds;

nothrow @nogc:

enum uint num_ble = 1;

bool ble_hw_open(uint port, ref const BLEConfig cfg)
{
    if (port || opened || cfg.tx_power || cfg.preferred_phy != BLEPhy.phy_1m || !start_radio())
        return false;
    opened = true;
    began = get_time();
    if (phase == Phase.failed || phase == Phase.idle)
        reset();
    return true;
}

bool ble_hw_starting(uint port)
    => !port && opened && !ble_hw_failed(port) && !up;

bool ble_hw_failed(uint port)
    => !port && opened && (phase == Phase.failed || host_failed);

bool ble_hw_stop(uint port)
{
    if (port || !opened)
        return true;
    if (phase == Phase.running)
    {
        host_stop();
        reset();
    }
    stopping = true;
    return phase != Phase.resetting;
}

void ble_hw_close(uint port)
{
    if (port || !opened)
        return;
    ble_hw_stop(port);
    opened = stopping = false;
}

bool ble_hw_service(uint port, size_t budget)
{
    if (port || !opened || servicing)
        return false;
    servicing = true;
    scope(exit) servicing = false;
    service_radio_tasks();
    if (phase == Phase.radio && radio_ready())
    {
        if (start_controller())
            reset();
        else
            phase = Phase.failed;
    }
    if ((phase == Phase.radio || phase == Phase.resetting) && get_time() - began >= start_limit)
    {
        log_error("ble", "controller did not start");
        phase = Phase.failed;
    }
    for (; phase == Phase.running && rx_used && budget; --budget)
    {
        const end = rx_first + rx_used;
        const n = host_receive(rx[rx_first .. end < rx.length ? end : rx.length]);
        rx_first = (rx_first + cast(uint)n) % rx.length;
        rx_used -= n;
    }
    if (phase == Phase.running)
        host_service();
    return phase == Phase.running && rx_used;
}

MonoTime ble_hw_service_deadline(uint port)
{
    if (!opened)
        return MonoTime.init;
    const next = radio_tasks_deadline();
    if (phase == Phase.radio || phase == Phase.resetting)
        return earliest(next, began + start_limit);
    return phase == Phase.running ? earliest(next, host_deadline()) : next;
}

void ble_hw_poll(uint port)
{
    if (ble_hw_service(port, 32))
        wake(Radio.ble);
}

mixin HciDriver!(opened, up);

BLEAdv ble_hw_adv_start(uint port, ref const BLEAdvConfig cfg)
{
    if (!opened || cfg.tx_power || !host_adv_start(cfg))
        return BLEAdv.init;
    return BLEAdv(0);
}

void ble_hw_set_ready_callback(BLEReadyCallback cb) { set_wake(Radio.ble, cb); }

uint ble_hw_take_rx_drops(uint port)
{
    const n = rx_lost;
    rx_lost = 0;
    return n + host_take_rx_drops();
}

/// Takes one packet from a controller task. Adverts leave room for the packets the host cannot lose.
package void controller_received(const(ubyte)[] packet, bool advert)
{
    if (phase == Phase.resetting && packet.length >= 7 && packet[1] == 0x0e && packet[4] == 0x03 && packet[5] == 0x0c)
    {
        phase = packet[6] ? Phase.failed : Phase.idle;
        if (phase == Phase.idle && opened && !stopping)
        {
            rx_used = 0;
            phase = Phase.running;
            host_start(&send, null, null, () { wake(Radio.ble); });
            // Leaves the shared antenna to Wi-Fi for beacons and association.
            host_scan_limit(100, 10);
        }
    }
    else if (phase == Phase.running)
    {
        if (rx.length - rx_used < packet.length + (advert ? rx.length / 2 : 0))
        {
            ++rx_lost;
            return;
        }
        foreach (i, b; packet)
            rx[(rx_first + rx_used + i) % rx.length] = b;
        rx_used += packet.length;
    }
    wake(Radio.ble);
}


private:

enum Phase : ubyte
{
    radio,      // waiting for the Wi-Fi firmware, which owns the radio
    resetting,
    idle,
    running,
    failed,
}

enum start_limit = 3.seconds;

__gshared Phase phase;
__gshared bool opened, stopping, servicing;
__gshared MonoTime began;
__gshared ubyte[2048] rx;
__gshared uint rx_first, rx_used, rx_lost;

bool up()
    => opened && phase == Phase.running && host_ready;

// The service sets the host's next timeout, and sends again once the controller has emptied a full queue.
bool send(const(ubyte)[] packet)
{
    const sent = controller_send(packet);
    if (sent || !controller_ready())
        wake(Radio.ble);
    return sent;
}

void reset()
{
    static immutable ubyte[4] command = [HciPacket.command, 0x03, 0x0c, 0];
    began = get_time();
    phase = send(command) ? Phase.resetting : Phase.failed;
}
