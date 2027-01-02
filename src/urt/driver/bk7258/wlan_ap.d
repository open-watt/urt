/// The access points, open or WPA2-PSK. A task owns each network from start to stop, and admits its clients: the MAC
/// passes the management frames up, and only keeps the table of clients.
module urt.driver.bk7258.wlan_ap;

import urt.crypto.pbkdf2 : Pbkdf2Sha1;
import urt.driver.bk7258.wlan_link;
import urt.driver.bk7258.wlan_sta : sta_channel;
import urt.driver.bk7258.wpan : wifi_uses_radio;
import urt.driver.four_address : FourAddress, is_announcement, Route;
import urt.driver.vendor_tasks : task_create, task_sleep, wait_for;
import urt.driver.wifi;
import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie;
import urt.driver.wpa.authenticator : WpaApAuthenticator;
import urt.driver.wpa.beacon : beacon_extended_rates, beacon_rates, build_beacon_head, build_beacon_tail, matches_ap_probe;
import urt.driver.wpa.fourway : wpa_handshake_reason_message;
import urt.log;
import urt.mem.pagepool : page_free;

nothrow @nogc:
package:

/// The MAC's table, less the entry for the network the station joins. The access points share it.
enum ubyte max_clients = 4;

alias ApNotify = void function(WifiEvent event, WifiVif vif, const(ubyte)[] peer) nothrow @nogc;

/// Accepted while down, or while the previous network is still closing.
bool ap_start(WifiVif vif, ref const WifiApConfig cfg, ApNotify notify)
    => aps[vif - WifiVif.ap].request(cfg, notify);

/// Takes effect at once. The task then turns the transmitter off. False if there was nothing to stop.
bool ap_stop(WifiVif vif)
    => aps[vif - WifiVif.ap].stop();

/// A task still has work after the radio closes.
bool ap_busy()
{
    foreach (ref ap; aps)
        if (ap.state != State.idle)
            return true;
    return false;
}

/// A second access point has the station's address, so it has to stop before a station can start.
bool ap_pair_active()
{
    foreach (ref ap; aps[1 .. $])
        if (ap.active)
            return true;
    return false;
}

/// The channel of the running networks, 0 without any.
ubyte ap_channel()
{
    foreach (ref ap; aps)
        if (ap.state == State.running)
            return ap.channel;
    return 0;
}

/// The channel that another network has to use too, 0 without any.
ubyte ap_shared_channel()
{
    foreach (ref ap; aps)
        if (ap.active)
            return ap.channel;
    return 0;
}

bool ap_transmit(WifiVif vif, const(ubyte)[] frame)
{
    const slot = slot_of(vif);
    bridges.learn(slot, bridges.host, frame[6 .. 12]);
    return forward(vif, bridges.route(slot, bridges.host, frame[0 .. 6]), bridges.host, frame);
}

/// The MAC leaves frames between clients to the host. Returns whether the frame is also for this device.
bool ap_receive(WifiVif vif, ubyte peer, const(ubyte)[] frame)
{
    const mac = mac_address(vif);
    if (frame[0 .. 6] == mac[])
    {
        if (!bridges.bridges(peer) || !is_announcement(frame, false))
            return true;
        announce(vif, peer, *bridges.address(peer), true);
        return false;
    }
    const slot = slot_of(vif);
    bridges.learn(slot, peer, frame[6 .. 12]);
    const route = bridges.route(slot, peer, frame[0 .. 6]);
    forward(vif, route, peer, frame);
    return route.host;
}

void ap_bridging(ubyte peer, bool encrypted)
{
    const slot = bridges.access_point(peer);
    if (slot < max_aps && (encrypted || !aps[slot].secured))
        bridges.bridging(peer);
}

size_t ap_clients(WifiStaInfo[] list)
{
    size_t used;
    foreach (ref c; clients)
        if (c.admitted && used < list.length)
            list[used++] = WifiStaInfo(c.mac, cast(byte)bk7258_wlan_rssi(c.peer));
    return used;
}


private:

enum State : ubyte { idle, starting, running, stopping }

struct Client
{
    ubyte[6] mac;
    ubyte peer = no_vif;    // the MAC's index
    WifiVif vif;
    bool admitted;          // logged in, or on an open network
    ubyte unanswered;
    ulong heard;            // ms
}

enum ulong quiet_ms = 60_000, answer_ms = 5_000;
enum ubyte probes = 3;
enum uint derive_slice = 32;
enum ushort leaving = 3, inactive = 4, wrong_password = 15, network_full = 17, no_shared_rate = 18;
enum size_t beacon_map = 6;

__gshared AccessPoint[max_aps] aps;
__gshared Client[max_clients] clients;
__gshared FourAddress!(max_clients + 1) bridges;  // by the MAC's index, which the station has one of

Client* find(const(ubyte)[6] mac)
{
    foreach (ref c; clients)
        if (c.peer != no_vif && c.mac == mac)
            return &c;
    return null;
}

ubyte slot_of(WifiVif vif)
    => cast(ubyte)(vif - WifiVif.ap);

bool forward(WifiVif vif, Route route, ubyte from, const(ubyte)[] frame)
{
    bool sent;
    if (route.has_copies)
        foreach (ubyte peer; 0 .. max_clients + 1)
            if (bridges.sends(route, slot_of(vif), from, peer))
                sent |= transmit(vif, frame, peer);
    if (route.air)
        sent |= transmit(vif, frame);
    return sent;
}

AccessPoint* host(ref const Client c)
    => &aps[c.vif - WifiVif.ap];

void drop(ref Client c)
{
    auto ap = host(c);
    const announce = c.admitted && ap.state == State.running;
    const mac = c.mac;
    if (ap.secured)
        ap.authenticator.station_leave(mac);
    bk7258_wlan_remove_client(c.peer);
    bridges.leave(c.peer);
    c = Client.init;
    if (announce)
        ap.publish(WifiEvent.ap_sta_disconnected, ap.vif, mac[]);
}

void admit(ref Client c)
{
    if (bk7258_wlan_authorize(c.peer) != 0)
        return drop(c);
    c.admitted = true;
    bridges.join(c.peer, slot_of(c.vif), c.mac);
    host(c).publish(WifiEvent.ap_sta_connected, c.vif, c.mac[]);
}

bool send_to_client(const(ubyte)[6] peer, const(ubyte)[] eapol)
{
    auto c = find(peer);
    return c && send_login(c.vif, peer, eapol);
}

bool add_client_key(const(ubyte)[6] peer, const(ubyte)[] key)
{
    auto c = find(peer);
    return c && add_key(c.vif, c.peer, 0, key);
}

bool add_group_key(const(ubyte)[6] peer, ubyte index, const(ubyte)[] key, const(ubyte)[] rsc)
{
    auto c = find(peer);
    if (!c)
        return false;
    // The key is common to all clients. Loading it again would restart its packet numbers.
    auto ap = host(*c);
    if (!ap.group_loaded)
        ap.group_loaded = add_key(c.vif, all_peers, index, key);
    return ap.group_loaded;
}

void login_finished(const(ubyte)[6] peer, bool success, ushort reason)
{
    auto c = find(peer);
    if (!c)
        return;
    if (success)
        return admit(*c);
    writeWarning("AP refused a client. ", wpa_handshake_reason_message(reason));
    host(*c).refuse(0xc0, peer, wrong_password);
    drop(*c);
}

void probed(ubyte peer, bool present)
{
    foreach (ref c; clients)
        if (c.peer == peer && present)
        {
            c.heard = now_ms();
            c.unanswered = 0;
        }
}

void put(ref ubyte[256] frame, ref size_t at, uint value)
{
    frame[at++] = value & 0xff;
    frame[at++] = value >> 8 & 0xff;
}

extern(C) void bk7258_ap_task(void* ap)
{
    (cast(AccessPoint*)ap).run();
}

struct AccessPoint
{
nothrow @nogc:
    State state;
    ApNotify publish;
    char[32] name_buffer = 0;
    char[64] secret = 0;
    size_t name_length, secured;
    ubyte channel, client_limit;
    bool hidden, wanted, group_loaded;
    WpaApAuthenticator authenticator;
    static assert(WpaApAuthenticator.max_stations == max_clients);
    ubyte[32] pmk;
    ubyte[192] beacon;
    size_t beacon_length, map_at;

    bool request(ref const WifiApConfig cfg, ApNotify notify)
    {
        const wpa2 = cfg.auth == WifiAuth.wpa2_psk, password = cfg.password.length;
        if ((state != State.idle && state != State.stopping) || wanted || !cfg.ssid.length || cfg.ssid.length > 32 ||
            (!wpa2 && cfg.auth != WifiAuth.open) || wpa2 != (password != 0) || (wpa2 && (password < 8 || password > 63)) ||
            cfg.bandwidth != WifiBandwidth.bw_20mhz || cfg.max_clients > max_clients || !channel_hosts(cfg.channel) ||
            (ap_shared_channel() && ap_shared_channel() != cfg.channel))
            return false;
        if (state == State.idle && !task_create(&bk7258_ap_task, "wlan-ap", 8192, &this, 1))
            return false;
        name_length = cfg.ssid.length;
        name_buffer[0 .. name_length] = cfg.ssid;
        wipe(secret);
        secured = password;
        secret[0 .. secured] = cfg.password;
        hidden = cfg.hidden;
        channel = cfg.channel;
        client_limit = cfg.max_clients;
        publish = notify;
        if (state == State.idle)
            state = State.starting;
        else
            wanted = true;
        return true;
    }

    bool stop()
    {
        const waiting = wanted;
        wanted = false;
        if (state == State.starting || state == State.running)
        {
            state = State.stopping;
            link_changed(vif, false);
        }
        else if (!waiting)
            return false;
        publish(WifiEvent.ap_stopped, vif, null);
        return true;
    }

    bool active() const
        => wanted || state == State.starting || state == State.running;

    const(char)[] name()
        => name_buffer[0 .. name_length];

    WifiVif vif()
        => cast(WifiVif)(WifiVif.ap + (&this - aps.ptr));

    ref typeof(interfaces[0]) side()
        => interfaces[vif];

    string prepare_login()
    {
        Pbkdf2Sha1 kdf;
        if (!kdf.begin(cast(const(ubyte)[])secret[0 .. secured], cast(const(ubyte)[])name, 4096, pmk[]))
            return "key derivation";
        while (!kdf.step(derive_slice))
        {
            task_sleep(0);
            if (state != State.starting)
                return "key derivation, in time";
        }
        wipe(secret);
        return null;
    }

    /// Names the step that failed, or returns null once the network is on the air.
    string start()
    {
        if (!open_interface(vif, () => state == State.starting))
            return "interface";
        // Opening the interface may have yielded to a station on a different channel.
        channel = ap_operating_channel(channel, sta_channel());
        if (!channel)
            return "station channel does not permit an access point";
        const mac = mac_address(vif);
        map_at = build_beacon_head!true(beacon[], mac, hidden ? null : name, channel, secured != 0);
        static immutable ubyte[beacon_map] empty_map = [5, 4, 0, 2, 0, 0];
        beacon[map_at .. map_at + beacon_map] = empty_map;
        beacon_length = map_at + beacon_map + build_beacon_tail(beacon[map_at + beacon_map .. $], secured != 0, channel);
        if (secured)
        {
            authenticator = typeof(authenticator).init;
            authenticator.hooks.send_eapol = &send_to_client;
            authenticator.hooks.install_pairwise_key = &add_client_key;
            authenticator.hooks.install_group_key = &add_group_key;
            authenticator.hooks.handshake_complete = &login_finished;
            group_loaded = false;
            if (!authenticator.configure_pmk(pmk, mac, wpa2_psk_ccmp_rsn_ie[]))
                return "WPA2 authenticator";
        }
        on_probed = &probed;
        if (bk7258_wlan_start_ap(side.vif, channel, beacon.ptr, cast(ushort)beacon_length, cast(ushort)map_at, secured != 0) != 0)
            return "beacon";
        return null;
    }

    void close()
    {
        // Clients would otherwise go on sending until they miss enough beacons.
        bool told;
        foreach (ref c; clients)
            if (c.peer != no_vif && c.vif == vif)
            {
                refuse(0xc0, c.mac, leaving);
                told = true;
            }
        if (told)
            task_sleep(50);
        foreach (ref c; clients)
            if (c.peer != no_vif && c.vif == vif)
                drop(c);
        bridges.close(slot_of(vif));
        if (side.vif != no_vif)
            bk7258_wlan_stop_ap(side.vif);
        close_interface(vif);
        authenticator = typeof(authenticator).init;
    }

    /// Returns how long it can wait for the next event, in ms, or -1 for as long as it takes.
    int serve()
    {
        while (auto page = side.management.pop())
        {
            manage(cast(const(ubyte)[])page.data);
            page_free(page);
        }
        while (auto page = side.logins.pop())
        {
            const frame = cast(const(ubyte)[])page.data;
            authenticator.handle_eapol(frame[6 .. 12], frame[14 .. $]);
            page_free(page);
        }
        if (authenticator.needs_tick)
            authenticator.tick(now_ms() * 1000);

        const now = now_ms();
        ulong due = ulong.max;
        void by(ulong ms)
        {
            if (ms < due)
                due = ms;
        }
        if (authenticator.next_tick != ulong.max)
            by(authenticator.next_tick / 1000 + 1);
        foreach (ref c; clients)
        {
            if (c.peer == no_vif || c.vif != vif)
                continue;
            // A client that saves power can miss every probe, but the MAC notes each frame it sends.
            const idle = bk7258_wlan_idle(c.peer);
            if (idle < quiet_ms)
                c.unanswered = 0;
            const answer = c.heard + quiet_ms + c.unanswered * answer_ms;
            const quiet = idle < quiet_ms ? now + quiet_ms - idle : now;
            if (quiet > now || answer > now)
            {
                by(quiet > answer ? quiet : answer);
                continue;
            }
            if (c.unanswered == probes)
            {
                refuse(0xa0, c.mac, inactive);
                drop(c);
            }
            else
            {
                if (bk7258_wlan_probe_client(side.vif, c.peer) == 0)
                    ++c.unanswered;
                by(now + answer_ms);
            }
        }
        const after = now_ms();
        return due == ulong.max ? -1 : due > after ? cast(int)(due - after) : 1;
    }

    bool on_channel()
        => !sta_channel() || sta_channel() == channel;

    void run()
    {
        wifi_uses_radio(true);
        for (;;)
        {
            string failure = secured ? prepare_login() : null;
            while (!failure && state == State.starting)
            {
                failure = start();
                if (failure || state != State.starting)
                    break;
                state = State.running;
                link_changed(vif, true);
                publish(WifiEvent.ap_started, vif, null);
                while (state == State.running && on_channel())
                    wait_for(serve(), () => state != State.running || !on_channel() || side.management.first ||
                        side.logins.first);
                if (state == State.running)
                {
                    // Follow the station. The clients find the network again.
                    state = State.starting;
                    link_changed(vif, false);
                    close();
                }
            }
            if (failure && state == State.starting)
                log_warning("wlan", "access point failed at: ", failure);
            // A new request may be waiting already, and stopping again would cancel it.
            if (state != State.stopping)
                stop();
            close();
            pmk[] = 0;
            if (!wanted)
                break;
            wanted = false;
            state = State.starting;
        }
        wifi_uses_radio(false);
        state = State.idle;
    }

    size_t header(ubyte[] frame, ubyte kind, ref const ubyte[6] to)
    {
        const mac = mac_address(vif);
        frame[0 .. 24] = 0;
        frame[0] = kind;
        frame[4 .. 10] = to;
        frame[10 .. 16] = mac;
        frame[16 .. 22] = mac;
        return 24;
    }

    /// Ends an association, or the login before it.
    void refuse(ubyte kind, const(ubyte)[6] to, ushort reason)
    {
        ubyte[256] frame = void;
        size_t n = header(frame[], kind, to);
        put(frame, n, reason);
        bk7258_wlan_send_management(side.vif, frame.ptr, cast(ushort)n);
    }

    void answer_association(ubyte request, const(ubyte)[6] to, ushort outcome, ushort aid)
    {
        ubyte[256] frame = void;
        size_t n = header(frame[], request | 0x10, to);
        put(frame, n, secured ? 0x31 : 0x21);
        put(frame, n, outcome);
        put(frame, n, outcome ? 0 : aid | 0xc000);
        frame[n++] = 1;
        frame[n++] = 8;
        frame[n .. n + 8] = beacon_rates(channel);
        n += 8;
        if (band_of(channel) == WifiBand._2_4ghz)
        {
            frame[n++] = 50;
            frame[n++] = 4;
            frame[n .. n + 4] = beacon_extended_rates;
            n += 4;
        }
        bk7258_wlan_send_management(side.vif, frame.ptr, cast(ushort)n);
    }

    void answer_probe(const(ubyte)[6] to)
    {
        // The beacon without its traffic map, and with the name of a hidden network.
        ubyte[256] frame = void;
        enum size_t name_at = 36;
        size_t n = name_at;
        frame[0 .. n] = beacon[0 .. n];
        frame[0] = 0x50;
        frame[4 .. 10] = to;
        frame[n++] = 0;
        frame[n++] = cast(ubyte)name_length;
        frame[n .. n + name_length] = cast(const(ubyte)[])name;
        n += name_length;
        foreach (part; [beacon[name_at + 2 + beacon[name_at + 1] .. map_at], beacon[map_at + beacon_map .. beacon_length]])
        {
            frame[n .. n + part.length] = part;
            n += part.length;
        }
        bk7258_wlan_send_management(side.vif, frame.ptr, cast(ushort)n);
    }

    void manage(const(ubyte)[] frame)
    {
        enum ubyte probe_request = 0x40, authentication = 0xb0, association = 0, reassociation = 0x20, disassociation = 0xa0,
            deauthentication = 0xc0;
        const kind = cast(ubyte)(frame[0] & 0xfc);
        const ubyte[6] peer = frame[10 .. 16], mac = mac_address(vif);
        if (peer[0] & 1)
            return;
        if (kind == probe_request)
        {
            if (matches_ap_probe(frame, name, hidden))
                answer_probe(peer);
            return;
        }
        if (frame[4 .. 10] != mac[] || frame[16 .. 22] != mac[])
            return;

        auto c = find(peer);
        switch (kind)
        {
            case authentication:
                // Open system, first frame. WPA2 logs in after the association.
                if (frame.length < 30 || frame[24] || frame[25] || frame[26] != 1 || frame[27])
                    return;
                ubyte[256] reply = void;
                size_t n = header(reply[], authentication, peer);
                put(reply, n, 0);
                put(reply, n, 2);
                put(reply, n, 0);
                bk7258_wlan_send_management(side.vif, reply.ptr, cast(ushort)n);
                break;
            case association:
            case reassociation:
                if (frame.length < (kind == association ? 28 : 34))
                    return;
                // A client that lost the first answer asks again, and may also have started over with a new key.
                if (c)
                    drop(*c);
                associate(kind, peer, frame[kind == association ? 28 : 34 .. $]);
                break;
            case disassociation:
            case deauthentication:
                if (c && c.vif == vif)
                    drop(*c);
                break;
            default:
                break;
        }
    }

    void associate(ubyte kind, const(ubyte)[6] peer, const(ubyte)[] elements)
    {
        // The MAC cannot serve a client without a rate it knows.
        ubyte[12] rates;
        const count = shared_rates(elements, channel, rates);
        if (!count)
            return answer_association(kind, peer, no_shared_rate, 0);
        uint others;
        foreach (ref c; clients)
            others += c.peer != no_vif && c.vif == vif;
        foreach (i, ref c; clients)
        {
            if (others >= client_limit)
                break;
            if (c.peer != no_vif)
                continue;
            ubyte index = no_vif;
            const aid = cast(ushort)(i + 1);
            if (bk7258_wlan_add_client(side.vif, peer.ptr, aid, rates.ptr, count, &index) != 0)
                break;
            c = Client(peer, index, vif, false, 0, now_ms());
            answer_association(kind, peer, 0, aid);
            if (!secured)
                admit(c);
            else if (!authenticator.station_join(peer))
                drop(c);
            return;
        }
        answer_association(kind, peer, network_full, 0);
    }
}
