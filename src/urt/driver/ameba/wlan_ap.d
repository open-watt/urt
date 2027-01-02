/// The access point on wlan1, open or WPA2-PSK. A fibre owns each network from start to stop.
module urt.driver.ameba.wlan_ap;

version (AmebaD)
    version = AccessPoint;
else version (unittest)
    version = AccessPoint;

version (AccessPoint):

import urt.driver.ameba.trng : trng_ready, trng_seed;
import urt.driver.ameba.wlan_control;
import urt.driver.ameba.wlan_glue : WlanEvent;
import urt.driver.ameba.wlan_packets : link_changed;
import urt.driver.ameba.wlan_sta : sta_leaving;
import urt.driver.ameba.wlan_station : wlan_netif;
import urt.driver.vendor_tasks : task_create, task_sleep;
import urt.driver.wifi;
import urt.log;

version (AmebaD)
{
    import urt.driver.ameba.wlan_monitor : radio_channel;
    import urt.driver.ameba.wlan_wpa;
}
else
    import urt.driver.ameba.wlan_model;

nothrow @nogc:
package:

alias ApNotify = void function(WifiEvent event, const(ubyte)[] peer) nothrow @nogc;

/// The fibre still has work after the radio closes.
bool ap_busy()
    => state != State.idle;

/// The driver is changing the interface's mode, and reports that as a disconnect which does not say whose.
bool ap_switching()
    => switching;

/// The operating channel, 0 while down.
ubyte ap_channel()
    => state == State.running ? channel : 0;

/// Accepted while down, or while the previous network is still closing.
bool ap_start(ref const WifiApConfig cfg, ApNotify notify)
{
    const wpa2 = cfg.auth == WifiAuth.wpa2_psk;
    if ((state != State.idle && state != State.stopping) || wanted || !wlan_netif[1].device ||
        !acceptable(cfg.ssid, cfg.password) || (!wpa2 && cfg.auth != WifiAuth.open) ||
        wpa2 != (cfg.password.length != 0) || cfg.hidden || cfg.bandwidth != WifiBandwidth.bw_20mhz ||
        cfg.max_clients != wifi_default_ap_clients || !cfg.channel || cfg.channel > 13)
        return false;
    if (state == State.idle && !task_create(&run_ap, "wlan-ap", 8192, null, 6))
        return false;
    name_length = cfg.ssid.length;
    name[0 .. name_length] = cfg.ssid;
    wipe(secret);
    secured = cfg.password.length;
    secret[0 .. secured] = cfg.password;
    channel = cfg.channel;
    publish = notify;
    if (state == State.idle)
        state = State.starting;
    else
        wanted = true;
    return true;
}

/// Takes effect at once. The fibre then turns the transmitter off.
void ap_stop()
{
    wanted = false;
    wipe(secret);
    if (state != State.starting && state != State.running)
        return;
    state = State.stopping;
    link_changed(1, false);
    publish(WifiEvent.ap_stopped, null);
}

void ap_indication(WlanEvent event, const(ubyte)[] data)
{
    if (event == WlanEvent.softap_stop)
    {
        if (state == State.running)
            ap_stop();
        return;
    }
    if (event == WlanEvent.softap_start)
    {
        if (state == State.starting && submitted)
            indicated = true;
        return;
    }
    if (state != State.running)
        return;

    // The association indication borrows the management frame, whose second address is the peer.
    // Disassociation supplies just the peer address.
    if (event == WlanEvent.station_assoc)
    {
        if (data.length < 28 || (data[0] != 0 && data[0] != 0x20) ||
            (data[0] == 0x20 && data.length < 34))
            return;
        data = data[10 .. 16];
    }
    else if (event != WlanEvent.station_disassoc || data.length != 6)
        return;
    if ((data[0] & 1) || data == (ubyte[6]).init)
        return;
    if (event == WlanEvent.station_assoc)
    {
        // A secured station is only announced once it has proved that it knows the password.
        if (!secured)
            publish(WifiEvent.ap_sta_connected, data);
        return;
    }
    const announced = !secured || ap_wpa_leave(data[0 .. 6]);
    // Conservatively discard queued frames on any peer departure.
    link_changed(1, true);
    if (announced)
        publish(WifiEvent.ap_sta_disconnected, data);
}

private:

enum State { idle, starting, running, stopping }
__gshared State state;
__gshared ApNotify publish;
__gshared char[32] name = 0;
__gshared char[64] secret = 0;
__gshared size_t name_length, secured;
__gshared ubyte channel;
__gshared bool submitted, indicated, wanted, configured, switching;
__gshared ulong started;

enum ulong start_ms = 20_000, settle_ms = 200, stop_ms = 5_000;

/// Yields, until `ready` if there is one. False once the network should be abandoned.
bool proceed(scope bool delegate() nothrow @nogc ready = null)
{
    if (ready)
        wait_until(started + start_ms, () => state != State.starting || ready());
    else
        task_sleep(0);
    if (state == State.starting && now_ms() - started >= start_ms)
        ap_stop();
    return state == State.starting;
}

bool set_mode(uint mode)
{
    Request r;
    r.mode = mode;
    switching = true;
    const accepted = control(1, Command.set_mode, r);
    switching = false;
    return accepted;
}

string prepare_login()
{
    while (!trng_ready)
    {
        if (!trng_seed(16))
            return "random numbers";
        if (!proceed())
            return "random numbers, in time";
    }
    if (!ap_wpa_begin(name[0 .. name_length], secret[0 .. secured]))
        return "key derivation";
    while (!ap_wpa_derive())
        if (!proceed())
            return "key derivation, in time";
    wipe(secret);
    return null;
}

/// Names the step that failed. Any call to the driver can yield, and the network be stopped meanwhile.
string outcome(bool succeeded, string step)
    => succeeded && state == State.starting ? null : step;

/// Returns null once the network is on the air, or the step that failed.
string start()
{
    if (state != State.starting)
        return "request";
    started = now_ms();
    submitted = indicated = false;
    while (sta_leaving())
        if (!proceed(() => !sta_leaving()))
            return "station still leaving";
    configured = true;
    if (const failure = outcome(set_mode(mode_master), "mode"))
        return failure;
    while (!ap_applied())
        if (!proceed(() => ap_applied()))
            return "mode, in time";
    restore_station();
    Request r;
    r.bytes[6] = channel; // rtw_freq.i
    if (const failure = outcome(control(1, Command.set_freq, r), "channel"))
        return failure;
    if (secured)
        if (const failure = prepare_login())
            return failure;
    if (const failure = outcome(set_cipher(1, secured != 0), "encryption"))
        return failure;
    char[33] input = 0; // The driver writes to it.
    input[0 .. name_length] = name[0 .. name_length];
    r = Request.init;
    r.point = Request.Point(input.ptr, cast(ushort)name_length, 1);
    submitted = true; // The indication can arrive inside this call.
    if (const failure = outcome(control(1, Command.set_ap_ssid, r), "network name"))
        return failure;
    if (secured && !ap_wpa_start(&login_finished))
        return "WPA2 authenticator";
    while (!indicated)
        if (!proceed(() => indicated))
            return "start indication";
    r = Request.init;
    if (!control(1, Command.get_mode, r) || r.mode != mode_master ||
        !is_network(1, name[0 .. name_length], wlan_netif[1].mac))
        return "confirmation";
    const actual = current_channel(1); // Both interfaces share the radio, so a joined network decides the channel.
    if (const failure = outcome(actual && actual <= 14, "operating channel"))
        return failure;
    channel = actual;
    restore_station();
    return null;
}

/// Stops the beacons by leaving master mode, then waits out the indications that follow. The station
/// interface carries on.
bool close()
{
    const begun = now_ms();
    ulong asked;
    for (bool first = true;; first = false)
    {
        const active = ap_active();
        const now = now_ms();
        if (first || (active && now - asked >= settle_ms))
        {
            set_mode(mode_station);
            asked = now_ms();
        }
        else if (!active && now - asked >= settle_ms)
        {
            restore_station();
            return true;
        }
        else if (now - begun >= stop_ms)
            return false;
        const settled = asked + settle_ms, end = begun + stop_ms;
        wait_until(settled < end ? settled : end, () => ap_active() != active);
    }
}

void login_finished(const(ubyte)[6] station, bool success)
{
    if (success)
        publish(WifiEvent.ap_sta_connected, station[]);
}

extern(C) void run_ap(void*)
{
    for (;;)
    {
        configured = false;
        const failure = start();
        if (failure && state == State.starting)
            writeWarning("wlan: access point failed at: ", failure);
        if (!failure)
        {
            state = State.running;
            link_changed(1, true);
            publish(WifiEvent.ap_started, null);
            while (state == State.running)
            {
                if (secured)
                    ap_wpa_service();
                const tuned = radio_channel();
                const c = current_channel(1);
                if (c && state == State.running)
                    channel = c;
                wait_until(secured ? ap_wpa_due() : ulong.max,
                    () => state != State.running || radio_channel() != tuned || (secured && ap_wpa_pending()));
            }
        }
        // A new request may be waiting already, and stopping again would cancel it.
        if (state != State.stopping)
            ap_stop();
        ap_wpa_end();
        if (configured && !close())
        {
            give_up();
            writeError("wlan: access point did not stop, reboot required");
        }
        if (!wanted)
            break;
        wanted = false;
        state = State.starting;
    }
    state = State.idle;
}
