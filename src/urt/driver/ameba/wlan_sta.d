/// The station on wlan0, open or WPA2-PSK. A fibre owns each association from request to departure.
module urt.driver.ameba.wlan_sta;

version (AmebaD)
    version = Station;
else version (unittest)
    version = Station;

version (Station):

import urt.driver.ameba.trng : trng_ready, trng_seed;
import urt.driver.ameba.wlan_control;
import urt.driver.ameba.wlan_glue : WlanEvent;
import urt.driver.ameba.wlan_packets : link_changed;
import urt.driver.ameba.wlan_station : wlan_netif;
import urt.driver.vendor_tasks : task_create, task_sleep;
import urt.driver.wifi : WifiStaConfig, WifiBand, WifiEvent;

version (AmebaD)
    import urt.driver.ameba.wlan_wpa;
else
    import urt.driver.ameba.wlan_model;

nothrow @nogc:
package:

alias StaNotify = void function(WifiEvent event, string reason) nothrow @nogc;

/// Accepted while offline, or while the previous association is still closing.
bool sta_configure(ref const WifiStaConfig cfg)
{
    if (phase != Phase.idle && phase != Phase.closing)
        return false;
    forget();
    if (!acceptable(cfg.ssid, cfg.password) || cfg.pmf_required ||
        cfg.bssid != (ubyte[6]).init)
        return false;
    secured = cfg.password.length;
    secret[0 .. secured] = cfg.password;
    length = cfg.ssid.length;
    name[0 .. length] = cfg.ssid;
    return true;
}

bool sta_connect(StaNotify notify)
{
    if (!length || !wlan_netif[0].device || !notify || wanted)
        return false;
    publish = notify;
    if (phase == Phase.closing)
    {
        wanted = true;
        return true;
    }
    if (phase != Phase.idle || !task_create(&run_join, "sta-join", 8192, null, 6))
        return false;
    phase = Phase.starting;
    return true;
}

/// Limits which band may be joined, and leaves a network that is outside it.
void sta_limit(WifiBand band)
{
    if (band == allowed)
        return;
    allowed = band;
    if (band != WifiBand.any && (phase == Phase.starting || phase == Phase.submitted || (phase == Phase.online && !in_band(channel))))
        lose("The radio is now limited to another band");
}

/// Leaves the network without a further event.
void sta_end()
{
    wanted = false;
    forget();
    leave();
}

/// The fibre still has work after the radio closes.
bool sta_busy()
    => phase != Phase.idle;

/// The driver may still be on the network it was asked to leave, which decides the radio's channel.
bool sta_leaving()
    => phase == Phase.closing;

/// The channel of the joined network, 0 while offline.
ubyte sta_channel()
    => phase == Phase.online ? channel : 0;

void sta_indication(WlanEvent event, const(ubyte)[] data)
{
    if (phase != Phase.submitted && phase != Phase.online)
        return;
    if (event == WlanEvent.disconnect || event == WlanEvent.reconnection_fail)
        return lose(phase == Phase.online ? "Network lost" : secured && indicated ?
            "WPA2 login failed, check the password" : "Network not found or refused");
    if (event == WlanEvent.no_network && phase == Phase.submitted)
        return lose("Network not found");
    if (event != WlanEvent.connect || phase != Phase.submitted)
        return;
    if (data.length != 6 || data[0] & 1 || data == (ubyte[6]).init)
        return lose("Unexpected association");
    peer[] = data;
    indicated = true;
}

void sta_check()
{
    if (phase == Phase.online && (!rltk_wlan_running(0) || rltk_wlan_is_connected_to_ap() != 0))
        lose("Network lost");
}

private:

enum Phase { idle, starting, submitted, online, closing }
__gshared Phase phase;
__gshared StaNotify publish;
__gshared ubyte[6] peer;
__gshared char[32] name = 0;
__gshared size_t length;
__gshared char[64] secret = 0;
__gshared size_t secured; // password length, 0 for an open network
__gshared bool indicated, wanted, requested;
__gshared WifiBand allowed;
__gshared ubyte channel;
__gshared ulong started;

enum wpa2_only = 2;
enum ulong join_ms = 20_000, settle_ms = 200, leave_ms = 15_000;

extern(C) int rltk_wlan_is_connected_to_ap();
extern(C) ubyte rltk_wlan_running(ubyte);
extern(C) int rltk_wlan_set_wpa_mode(const(char)*, uint);

bool in_band(ubyte channel)
    => allowed == WifiBand.any || (allowed == WifiBand._2_4ghz) == (channel <= 14);

void forget()
{
    wipe(secret);
    secured = length = 0;
}

void leave()
{
    if (!sta_busy || phase == Phase.closing)
        return;
    phase = Phase.closing;
    link_changed(0, false);
}

void lose(string reason)
{
    if (!sta_busy || phase == Phase.closing)
        return;
    leave();
    publish(WifiEvent.sta_disconnected, reason);
}

/// Yields, until `ready` if there is one. False once the association should be abandoned.
bool proceed(scope bool delegate() nothrow @nogc ready = null)
{
    if (ready)
        wait_until(started + join_ms, () => phase == Phase.closing || ready());
    else
        task_sleep(0);
    if (phase != Phase.closing && now_ms() - started >= join_ms)
        lose(secured && indicated ? "WPA2 login timed out" : "Network not found");
    return phase != Phase.closing;
}

bool prepare_login()
{
    while (!trng_ready)
    {
        if (!trng_seed(16))
        {
            lose("No random numbers for WPA2");
            return false;
        }
        if (!proceed())
            return false;
    }
    if (!sta_wpa_begin(name[0 .. length], secret[0 .. secured]))
        return false;
    while (!sta_wpa_derive())
        if (!proceed())
            return false;
    wipe(secret);
    return true;
}

void join()
{
    if (phase != Phase.starting)
        return;
    started = now_ms();
    indicated = false;
    while (!rltk_wlan_running(0))
        if (!proceed(() => rltk_wlan_running(0) != 0))
            return;
    if (!limit_channels(allowed))
        return lose("Radio refused the band");
    if (secured && !prepare_login())
        return lose("WPA2 login could not start");
    if (!set_cipher(0, secured != 0) || (secured && rltk_wlan_set_wpa_mode("wlan0", wpa2_only) != 0))
        return lose("Radio refused the security settings");
    if (phase != Phase.starting)
        return;

    char[33] input = 0; // The driver writes to it.
    input[0 .. length] = name[0 .. length];
    Request r;
    r.point = Request.Point(input.ptr, cast(ushort)length, 1);
    requested = true;
    phase = Phase.submitted; // Indications can arrive inside the call.
    if (!control(0, Command.set_ssid, r))
        return lose("Radio refused the request");

    bool finished()
        => indicated && (!secured || sta_wpa_done());
    while (!finished())
    {
        if (!proceed(() => finished() || sta_wpa_pending()))
            return;
        sta_wpa_service();
        if (const failure = sta_wpa_failure())
            return lose(failure);
    }
    channel = current_channel(0);
    Encoding enc;
    enc.algorithm = ushort.max; // A driver that writes nothing must not pass for an open network.
    r = Request.init;
    r.point.data = &enc;
    if (!channel || !in_band(channel) || !is_network(0, name[0 .. length], peer) || rltk_wlan_is_connected_to_ap() != 0 ||
        !control(0, Command.get_encoding, r) || enc.algorithm != (secured ? alg_ccmp : alg_none))
        return lose("Joined network could not be confirmed");
    if (phase != Phase.submitted)
        return;
    phase = Phase.online;
    link_changed(0, true);
    publish(WifiEvent.sta_connected, null);

    while (phase == Phase.online)
    {
        if (secured)
        {
            sta_wpa_service();
            if (const failure = sta_wpa_failure())
                lose(failure);
        }
        sta_check();
        wait_until(ulong.max, () => phase != Phase.online || (secured && sta_wpa_pending()));
    }
}

extern(C) void run_join(void*)
{
    for (;;)
    {
        requested = false;
        join();
        sta_wpa_end();
        if (requested && !close())
        {
            give_up();
            publish(WifiEvent.sta_disconnected, "Radio did not leave the network, reboot required");
        }
        if (!wanted)
            break;
        wanted = false;
        phase = Phase.starting;
    }
    phase = Phase.idle;
}

/// Leaves the network, then waits out the indications that follow.
bool close()
{
    const begun = now_ms();
    ulong asked;
    // The driver ignores the request until it has joined, and goes on to finish the join.
    bool is_attached()
        => (station_state() & (StationState.linked | StationState.linking)) != 0 || rltk_wlan_is_connected_to_ap() == 0;
    // The result of a scan still running would be taken for that of the next join.
    bool is_quiet()
        => !is_attached() && !(station_state() & StationState.scanning);
    for (bool first = true;; first = false)
    {
        const attached = is_attached(), quiet = is_quiet();
        const now = now_ms();
        if (first || (attached && now - asked >= settle_ms))
        {
            Request r;
            r.bytes[1] = 1; // ARPHRD_ETHER, after lwIP's length byte
            r.bytes[7] = 1; // The driver takes the address 00:00:00:00:00:01 as a request to disconnect.
            control(0, Command.set_bssid, r);
            asked = now_ms();
        }
        else if (quiet && now - asked >= settle_ms)
            return true;
        else if (now - begun >= leave_ms)
            return false;
        const settled = asked + settle_ms, end = begun + leave_ms;
        wait_until((attached || quiet) && settled < end ? settled : end,
            () => is_attached() != attached || is_quiet() != quiet);
    }
}
