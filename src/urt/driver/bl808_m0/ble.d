/// Bluetooth LE on the BL808. The vendor controller runs beside Wi-Fi on the same radio tasks.
module urt.driver.bl808_m0.ble;

version (BL808_M0):

import urt.driver.ble_hci;
import urt.driver.bl808_m0.ble_port : controller_ready, controller_send, start_controller;
import urt.driver.bl808_m0.wifi : library_acquire, library_deadline, library_release, library_service, LibraryUser;
import urt.log : log_error;
import urt.time : get_time, MonoTime, seconds;

nothrow @nogc:

enum uint num_ble_hci = 1;
enum uint ble_hci_links = 4;

bool ble_hci_open(uint port, HciReady ready_)
{
    if (port || opened || !library_acquire(LibraryUser.ble))
        return false;
    ready = ready_;
    opened = true;
    began = get_time();
    if (phase == Phase.failed || phase == Phase.idle)
        reset();
    ble_signal_ready();
    return true;
}

bool ble_hci_close(uint port)
{
    if (port || !opened)
        return true;
    stopping = true;
    if (phase == Phase.running)
        reset();
    if (phase == Phase.resetting)
        return false;
    ready = null;
    opened = stopping = false;
    library_release(LibraryUser.ble);
    return true;
}

HciState ble_hci_state(uint port)
    => phase == Phase.failed ? HciState.failed : phase == Phase.running ? HciState.running : HciState.starting;

bool ble_hci_service(uint port, scope HciReceive receive)
{
    if (port || !opened)
        return false;
    library_service();
    if (phase == Phase.radio)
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
    for (uint budget = hci_batch; phase == Phase.running && rx_used && budget; --budget)
    {
        bool whole;
        while (!whole && rx_used)
        {
            whole = reader.put(rx[rx_first]);
            rx_first = (rx_first + 1) % rx.length;
            --rx_used;
        }
        if (whole)
            receive(reader.packet);
    }
    return phase == Phase.running && rx_used;
}

MonoTime ble_hci_deadline(uint port)
{
    if (!opened)
        return MonoTime.init;
    const own = phase == Phase.radio || phase == Phase.resetting ? began + start_limit : MonoTime.init;
    const next = library_deadline();
    return !own || (next && next < own) ? next : own;
}

// The service sends again once the controller has emptied a full queue.
bool ble_hci_send(uint port, const(ubyte)[] packet)
    => phase == Phase.running && send(packet);

/// Leaves the shared antenna to Wi-Fi for beacons and association.
HciScanTime ble_hci_scan_time(uint port, bool links_open)
    => HciScanTime(100, 10);

uint ble_hci_take_drops(uint port)
{
    const n = rx_lost;
    rx_lost = 0;
    return n;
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
            reader.clear();
            phase = Phase.running;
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
    ble_signal_ready();
}

package void ble_signal_ready()
{
    if (ready)
        ready();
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

__gshared HciReady ready;
__gshared Phase phase;
__gshared bool opened, stopping;
__gshared MonoTime began;
__gshared ubyte[2048] rx;
__gshared uint rx_first, rx_used, rx_lost;
__gshared HciReader reader;

bool send(const(ubyte)[] packet)
{
    const sent = controller_send(packet);
    if (sent || !controller_ready())
        ble_signal_ready();
    return sent;
}

void reset()
{
    static immutable ubyte[4] command = [HciPacket.command, 0x03, 0x0c, 0];
    began = get_time();
    phase = send(command) ? Phase.resetting : Phase.failed;
}
