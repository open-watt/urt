/// The station, open or WPA2-PSK. A task owns each association from request to departure.
module urt.driver.bk7258.wlan_sta;

import urt.driver.bk7258.wlan_link;
import urt.driver.bk7258.wlan_monitor : monitor_busy;
import urt.driver.bk7258.wpan : wifi_may_sleep, wifi_sleep_unsettled, wifi_uses_radio;
import urt.driver.four_address : is_announcement, Uplink;
import urt.driver.vendor_tasks : task_create, task_sleep, wait_for;
import urt.driver.wifi;
import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;
import urt.driver.wpa.fourway : wpa_handshake_reason_message;
import urt.driver.wpa.supplicant : WpaStaSupplicant;
import urt.mem.pagepool : page_free;

nothrow @nogc:
package:

alias StaNotify = void function(WifiEvent event, string reason, uint code) nothrow @nogc;

/// Accepted while offline, or while the previous association is still closing.
bool sta_configure(ref const WifiStaConfig cfg)
{
    const password = cfg.password.length;
    if ((phase != Phase.idle && phase != Phase.closing) || wanted || !cfg.ssid.length || cfg.ssid.length > 32 ||
        (password && (password < 8 || password > 63)) || cfg.pmf_required ||
        !channel_usable(0, cfg.band))
        return false;
    forget();
    secured = password;
    secret[0 .. secured] = cfg.password;
    name_length = cfg.ssid.length;
    name_buffer[0 .. name_length] = cfg.ssid;
    only = cfg.bssid;
    band = cfg.band;
    four_address = cfg.four_address;
    return true;
}

bool sta_connect(StaNotify notify)
{
    if (!name_length || wanted)
        return false;
    publish = notify;
    if (phase == Phase.closing)
    {
        wanted = true;
        return true;
    }
    if (phase != Phase.idle || !task_create(&bk7258_sta_task, "wlan-sta", 8192, null, 1))
        return false;
    phase = Phase.starting;
    return true;
}

/// Leaves the network without a further event.
void sta_end()
{
    wanted = false;
    forget();
    leave();
}

/// The task still has work after the radio closes.
bool sta_busy()
    => phase != Phase.idle;

/// Looking for a network or joining it, when another scan would interfere.
bool sta_joining()
    => phase == Phase.starting || wanted;

/// The channel of the joined network, 0 while offline.
ubyte sta_channel()
    => phase == Phase.online ? channel : 0;

/// Null while offline.
const(ubyte)[] sta_bssid()
    => phase == Phase.online ? bssid[] : null;

byte sta_rssi()
    => phase == Phase.online ? cast(byte)bk7258_wlan_rssi(peer) : 0;

bool sta_transmit(const(ubyte)[] frame)
{
    // Until the network shows that it bridges too, only other devices' frames risk being lost.
    const own = mac_address(WifiVif.sta);
    if (four_address && frame[0] & 1)
        uplink.sent(frame[6 .. 12], cast(uint)now_ms());
    return transmit(WifiVif.sta, frame, uplink.bridges || (four_address && frame[6 .. 12] != own[]) ? peer : all_peers);
}

/// Returns whether to pass the frame on.
bool sta_receive(const(ubyte)[] frame, bool has_four_addresses)
{
    if (!four_address)
        return true;
    const own = mac_address(WifiVif.sta);
    if (uplink.bridges && has_four_addresses && frame[0 .. 6] == own[] && frame[6 .. 12] == bssid[] && is_announcement(frame, true))
    {
        uplink.repeats = true;
        return false;
    }
    return !(frame[0] & 1) || !uplink.copied(frame, has_four_addresses, cast(uint)now_ms());
}

/// Whether an ordinary broadcast is a copy, or the station's own coming back.
bool sta_ignores(ubyte from, ref const ubyte[6] source)
    => four_address && phase == Phase.online && from == peer && uplink.spare(source, cast(uint)now_ms());

/// The peer sent a frame with four addresses. False unless it is the joined network.
bool sta_bridging(ubyte from, bool encrypted)
{
    if (phase != Phase.online || from != peer)
        return false;
    if (four_address && (encrypted || !secured))
        uplink.bridges = true;
    return true;
}


private:

enum Phase : ubyte { idle, starting, online, closing }
enum Join : ubyte { none, asked, accepted, refused, left }

enum ulong join_ms = 20_000;
enum int leave_ms = 2_000;
enum ulong address_ms = 15_000;     // enough for three DHCP requests
enum ushort leaving = 3;            // reason code
enum uint announcements = 4, announce_ms = 300;
enum int first_retry_ms = 5, last_retry_ms = 1_280;   // while the library does not accept that it may sleep
enum uint derive_slice = 32;        // PBKDF2 iterations between yields

__gshared Phase phase;
__gshared Join link;
__gshared bool wanted, login_done;
__gshared ushort login_failure;
__gshared uint status;
__gshared StaNotify publish;
__gshared char[32] name_buffer = 0;
__gshared char[64] secret = 0;
__gshared size_t name_length, secured;   // password length, 0 for an open network
__gshared ubyte[6] only, bssid;
__gshared WifiBand band;
__gshared bool four_address;
__gshared Uplink uplink;
__gshared ubyte channel, peer;
__gshared ulong started;
__gshared WpaStaSupplicant supplicant;

const(char)[] name()
    => name_buffer[0 .. name_length];

void forget()
{
    wipe(secret);
    secured = name_length = 0;
}

void leave()
{
    if (phase == Phase.idle || phase == Phase.closing)
        return;
    phase = Phase.closing;
    wifi_may_sleep(false);
    link_changed(WifiVif.sta, false);
    uplink = Uplink.init;
}

void lose(string reason, uint code = 0)
{
    if (phase == Phase.idle || phase == Phase.closing)
        return;
    leave();
    publish(WifiEvent.sta_disconnected, reason, code);
}

/// Yields, until `ready` if there is one. False once the association should be abandoned.
bool proceed(scope bool delegate() nothrow @nogc ready = null)
{
    const spent = now_ms() - started;
    if (ready && spent < join_ms)
        wait_for(cast(int)(join_ms - spent), () => phase != Phase.starting || ready());
    else
        task_sleep(0);
    if (phase == Phase.starting && now_ms() - started >= join_ms)
        lose(link == Join.accepted ? "WPA2 login timed out" : "Joining the network timed out");
    return phase != Phase.closing;
}

bool find_network()
{
    enum attempts = 3;
    foreach (_; 0 .. attempts)
    {
        if (!scan(name, 0, band))
        {
            lose("Radio refused the scan");
            return false;
        }
        if (phase != Phase.starting)
            return false;
        int best = int.min;
        bool unsuitable;
        each_network((ref const Network n) {
            if (n.name != name || (only != (ubyte[6]).init && n.address[0 .. 6] != only[]))
                return;
            const auth = network_auth(n.capabilities, n.elements);
            const usable = secured ? auth == WifiAuth.wpa2_psk || auth == WifiAuth.wpa_wpa2_psk || auth == WifiAuth.wpa2_wpa3_psk :
                auth == WifiAuth.open;
            unsuitable |= !usable;
            if (usable && n.rssi > best)
            {
                best = n.rssi;
                bssid = n.address[0 .. 6];
                channel = n.channel;
            }
        });
        if (best != int.min)
            return true;
        if (unsuitable)
        {
            lose(secured ? "Network does not offer WPA2-PSK" : "Network requires a login");
            return false;
        }
    }
    lose("Network not found");
    return false;
}

bool prepare_login()
{
    WifiStaConfig cfg;
    cfg.ssid = name;
    cfg.password = secret[0 .. secured];
    login_done = false;
    login_failure = 0;
    supplicant.hooks.send_eapol = (eapol) => send_login(WifiVif.sta, bssid, eapol);
    supplicant.hooks.install_pairwise_key = (key, rsc) => add_key(WifiVif.sta, peer, 0, key);
    supplicant.hooks.install_group_key = (index, key, rsc) => add_key(WifiVif.sta, all_peers, index, key);
    supplicant.hooks.auth_done = (reason) {
        login_done = reason == 0;
        login_failure = reason;
        return true;
    };
    if (!supplicant.configure_deferred(cfg))
        return false;
    while (!supplicant.pmk_step(derive_slice))
        if (!proceed())
            return false;
    wipe(secret);
    supplicant.begin_association(mac_address(WifiVif.sta), wpa2_psk_ccmp_rsn_ie[]);
    return true;
}

/// Handles waiting login frames, including group key updates once connected. False if the login failed.
bool service_login()
{
    while (auto page = interfaces[WifiVif.sta].logins.pop())
    {
        supplicant.receive_eapol((cast(const(ubyte)[])page.data)[14 .. $]);
        page_free(page);
    }
    if (login_failure)
        lose(cast(string)wpa_handshake_reason_message(login_failure));
    return !login_failure;
}

void join()
{
    started = now_ms();
    if (!open_interface(WifiVif.sta, () => phase == Phase.starting))
        return lose("Radio refused the interface");
    if (secured && !prepare_login())
        return lose("WPA2 login could not start");
    if (phase != Phase.starting || !find_network())
        return;

    const(ubyte)[] element = secured ? wpa2_psk_ccmp_rsn_ie[] : null;
    link = Join.asked;
    on_joined = &joined;
    on_left = &left;
    if (bk7258_wlan_join(interfaces[WifiVif.sta].vif, name.ptr, cast(ubyte)name.length, bssid.ptr, channel, element.ptr,
        cast(ubyte)element.length) != 0)
    {
        link = Join.none;
        return lose("Radio refused the request");
    }
    while (link == Join.asked)
        if (!proceed(() => link != Join.asked))
            return;
    if (link != Join.accepted)
        return lose("Network refused the station", status);

    if (secured)
    {
        while (!login_done)
        {
            if (!service_login() ||
                !proceed(() => login_done || link != Join.accepted || interfaces[WifiVif.sta].logins.first))
                return;
            // Networks answer a wrong password by dropping the station.
            if (link != Join.accepted)
                return lose("WPA2 login failed, check the password", status);
        }
    }
    if (bk7258_wlan_authorize(peer) != 0)
        return lose("Radio refused the login");
    if (phase != Phase.starting)
        return;
    phase = Phase.online;
    link_changed(WifiVif.sta, true);
    publish(WifiEvent.sta_connected, null, 0);
    const online = now_ms();
    uint announced;
    int retry = first_retry_ms;
    while (phase == Phase.online)
    {
        if (link != Join.accepted)
            lose("Network lost", status);
        else if (!secured || service_login())
        {
            // The network may still be finishing the login when the first one arrives.
            if (four_address && !uplink.repeats && announced < announcements && now_ms() - online >= announced * announce_ms)
            {
                announce(WifiVif.sta, peer, bssid, false);
                ++announced;
            }
            // Some networks never assign an address, and 802.15.4 hears nothing until the station sleeps.
            bool may_sleep()
                => !monitor_busy() && (interfaces[WifiVif.sta].addressed || now_ms() - online >= address_ms);
            const sleeps = may_sleep();
            wifi_may_sleep(sleeps);
            const unsettled = wifi_sleep_unsettled();

            int due = -1;
            void by(ulong ms)
            {
                const left = ms > now_ms() ? cast(int)(ms - now_ms()) : 1;
                if (due < 0 || left < due)
                    due = left;
            }
            if (four_address && !uplink.repeats && announced < announcements)
                by(online + announced * announce_ms);
            if (!interfaces[WifiVif.sta].addressed && now_ms() - online < address_ms)
                by(online + address_ms);
            if (unsettled)
                by(now_ms() + retry);
            retry = !unsettled ? first_retry_ms : retry < last_retry_ms ? retry * 2 : retry;
            wait_for(due, () => phase != Phase.online || link != Join.accepted ||
                (secured && interfaces[WifiVif.sta].logins.first) || may_sleep() != sleeps ||
                (!unsettled && wifi_sleep_unsettled()));
        }
    }
}

void close()
{
    supplicant.hooks.auth_done = null;
    supplicant.disconnected(0);
    supplicant = WpaStaSupplicant.init;
    if (link == Join.asked || link == Join.accepted)
    {
        bk7258_wlan_leave(interfaces[WifiVif.sta].vif, leaving);
        wait_for(leave_ms, () => link == Join.left || link == Join.refused);
    }
    link = Join.none;
    on_joined = null;
    on_left = null;
    close_interface(WifiVif.sta);
}

extern(C) void bk7258_sta_task(void*)
{
    wifi_uses_radio(true);
    for (;;)
    {
        join();
        leave();
        close();
        if (!wanted)
            break;
        wanted = false;
        phase = Phase.starting;
    }
    wifi_uses_radio(false);
    phase = Phase.idle;
}

void joined(uint outcome, const(ubyte)[6] address, ubyte index)
{
    if (link != Join.asked)
        return;
    status = outcome;
    link = outcome ? Join.refused : Join.accepted;
    if (outcome)
        return;
    peer = index;
    bssid = address;
    // The network sends its first login frame at once.
    if (secured)
        supplicant.associated(address);
}

void left(uint reason)
{
    status = reason;
    link = Join.left;
}
