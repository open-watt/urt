module urt.driver.bk7231.radio_ap;

version (BekenRadio) version = RadioAp;
else version (BK7238) version (unittest) version = RadioAp;
version (RadioAp):

import urt.crypto.pbkdf2 : Pbkdf2Sha1;
import urt.driver.bk7231.timer : mtime_freq_hz;
import urt.driver.wifi : WifiApConfig, WifiAuth;
import urt.driver.wpa : WpaApAuthenticator, wpa2_psk_ccmp_rsn_ie, wpa_max_eapol_len;
import urt.time : MonoTime, getTime, msecs, seconds;

nothrow @nogc:

// Key and port confirmations carry no peer, only a status. The MAC answers in
// order, so remember who each request was for.
private struct Requests
{
nothrow @nogc:
    ubyte[8] owners;
    ubyte count;

    bool push(ubyte owner)
    {
        if (count == owners.length)
            return false;
        owners[count++] = owner;
        return true;
    }

    ubyte pop()
    {
        immutable owner = owners[0];
        foreach (i; 1 .. count)
            owners[i - 1] = owners[i];
        --count;
        return owner;
    }

    void forget(ubyte owner)
    {
        foreach (ref o; owners[0 .. count])
            if (o == owner)
                o = invalid;
    }
}

private struct Client
{
    ubyte[6] mac;
    ubyte station = invalid;
    ubyte keys;
    bool authorized;
}

private enum invalid = ubyte.max;
private enum uplink = invalid - 1;
private __gshared
{
    WpaApAuthenticator auth;
    Pbkdf2Sha1 kdf;
    ubyte[63] password;
    ubyte[32] ssid;
    ubyte[6] address;
    ubyte vif = invalid;
    Client[max_peers] clients;
    Requests key_requests, port_requests;
    bool group_loaded, failed;
    MonoTime confirm_by, tick_at;
}

package enum max_peers = 2;
package __gshared bool secured, deriving;

void clear_security()
{
    auth = WpaApAuthenticator.init;
    kdf = Pbkdf2Sha1.init;
    password[] = 0;
    ssid[] = 0;
    vif = invalid;
    clients[] = Client.init;
    secured = deriving = group_loaded = failed = false;
    tick_at = MonoTime.init;
}

/// Follows a MAC reset, which discards every outstanding request.
void clear_requests()
{
    key_requests.count = port_requests.count = 0;
    confirm_by = MonoTime.init;
}

bool prepare_security(ref const WifiApConfig cfg, const(ubyte)[6] mac)
{
    clear_security();
    if (cfg.auth == WifiAuth.open)
        return true;
    if (cfg.auth != WifiAuth.wpa2_psk || cfg.password.length < 8 || cfg.password.length > password.length ||
        !cfg.ssid.length || cfg.ssid.length > ssid.length || cfg.max_clients > max_peers)
        return false;
    password[0 .. cfg.password.length] = cast(const(ubyte)[])cfg.password;
    ssid[0 .. cfg.ssid.length] = cast(const(ubyte)[])cfg.ssid;
    address = mac;
    auth.hooks.send_eapol = &send;
    auth.hooks.install_pairwise_key = &pairwise;
    auth.hooks.install_group_key = &group;
    auth.hooks.handshake_complete = &complete;
    secured = deriving = kdf.begin(password[0 .. cfg.password.length], ssid[0 .. cfg.ssid.length], 4096, auth.pmk[]).succeeded;
    return secured;
}

bool derive_slice()
{
    immutable until = getTime() + msecs(4);
    do
    {
        if (kdf.step(8))
        {
            password[] = 0;
            kdf = Pbkdf2Sha1.init;
            deriving = false;
            return true;
        }
    }
    while (getTime() < until);
    return false;
}

MonoTime security_deadline()
    => !confirm_by || (tick_at && tick_at < confirm_by) ? tick_at : confirm_by;

bool security_tick(MonoTime now)
{
    if (confirm_by && now >= confirm_by)
        return false;
    if (tick_at && now >= tick_at)
    {
        auth.tick(now.ticks / (mtime_freq_hz / 1_000_000));
        tick_at = auth.needs_tick() ? now + msecs(100) : MonoTime.init;
    }
    return !failed;
}

bool permit_tx(const(ubyte)[] frame)
{
    if (!secured)
        return true;
    if (!(frame[0] & 1))
    {
        auto c = find(frame[0 .. 6]);
        return c && c.authorized;
    }
    foreach (ref c; clients)
        if (c.authorized)
            return true;
    return false;
}

bool permit_rx(const(ubyte)[] frame)
{
    if (!secured)
        return true;
    auto c = find(frame[6 .. 12]);
    if (!c)
        return false;
    if (frame[12] != 0x88 || frame[13] != 0x8e)
        return c.authorized;
    auth.handle_eapol(c.mac, frame[14 .. $]);
    return false;
}

/// The station shares the MAC's request queue with the access point.
void expect_uplink_key()
{
    if (!key_requests.push(uplink))
        failed = true;
}

enum Confirmed { uplink, client, failed }

Confirmed confirm_key(ubyte status)
{
    if (!key_requests.count)
        return Confirmed.uplink;
    immutable owner = key_requests.pop();
    await_confirmation();
    if (owner == uplink)
        return Confirmed.uplink;
    if (status)
        return Confirmed.failed;
    if (owner != invalid && !--clients[owner].keys)
    {
        if (!port_requests.push(owner) || urt_rw_control_port(clients[owner].station, 1))
            return Confirmed.failed;
    }
    await_confirmation();
    return Confirmed.client;
}

bool confirm_port()
{
    if (!port_requests.count)
        return false;
    immutable owner = port_requests.pop();
    if (owner != invalid)
    {
        clients[owner].authorized = true;
        urt_rw_ap_joined(owner);
    }
    await_confirmation();
    return true;
}

extern(C) bool urt_ap_accept(const(ubyte)* ies, ushort length)
{
    import urt.driver.bk7231.radio_scan : accepts_psk;
    return accepts_psk(ies[0 .. length]);
}

extern(C) bool urt_ap_handshaking(ubyte slot)
    => clients[slot].station != invalid && !clients[slot].authorized && !failed;

extern(C) void urt_ap_join(ubyte id, ubyte slot, ubyte station, const(ubyte)* mac)
{
    if (failed || !secured || deriving)
    {
        failed = true;
        return;
    }
    bool alone = true;
    foreach (ref c; clients)
        alone &= c.station == invalid;
    vif = id;
    clients[slot] = Client(mac[0 .. 6], station);
    // Nobody holds the group key once the last client has gone.
    if (alone)
    {
        group_loaded = false;
        if (!auth.configure_pmk(auth.pmk, address, wpa2_psk_ccmp_rsn_ie[]).succeeded)
            failed = true;
    }
    if (!auth.station_join(clients[slot].mac))
        failed = true;
    tick_at = getTime() + msecs(100);
}

extern(C) void urt_ap_leave(ubyte slot)
{
    if (clients[slot].station == invalid)
        return;
    auth.station_leave(clients[slot].mac);
    key_requests.forget(slot);
    port_requests.forget(slot);
    clients[slot] = Client.init;
}

private:

version (BekenRadio) extern(C)
{
    int urt_rw_transfer(ubyte, ubyte*, uint);
    int urt_rw_key_add_ccmp(ubyte, ubyte, ubyte, const(ubyte)*, ubyte, const(ubyte)*);
    int urt_rw_control_port(ubyte, int);
    void urt_rw_ap_drop(ubyte, ubyte);
    void urt_rw_ap_joined(ubyte);
    void urt_rw_ap_login_failed(ushort);
}

Client* find(const(ubyte)[6] mac)
{
    foreach (ref c; clients)
        if (c.station != invalid && c.mac == mac)
            return &c;
    return null;
}

void await_confirmation()
{
    confirm_by = key_requests.count || port_requests.count ? getTime() + seconds(2) : MonoTime.init;
}

bool send(const(ubyte)[6] mac, const(ubyte)[] payload)
{
    if (payload.length > wpa_max_eapol_len)
        return false;
    ubyte[14 + wpa_max_eapol_len] frame = void;
    frame[0 .. 6] = mac[];
    frame[6 .. 12] = address[];
    frame[12] = 0x88;
    frame[13] = 0x8e;
    frame[14 .. 14 + payload.length] = payload;
    return !urt_rw_transfer(vif, frame.ptr, cast(uint)(14 + payload.length));
}

bool pairwise(const(ubyte)[6] mac, const(ubyte)[] tk)
{
    immutable ubyte[6] zero = 0;
    auto c = find(mac);
    return c && install(*c, c.station, 0, tk, zero[]);
}

bool group(const(ubyte)[6] mac, ubyte index, const(ubyte)[] gtk, const(ubyte)[] rsc)
{
    // The key is common to all clients. Loading it again would restart its packet numbers.
    if (group_loaded)
        return true;
    auto c = find(mac);
    return group_loaded = c && install(*c, invalid, index, gtk, rsc);
}

bool install(ref Client c, ubyte index, ubyte id, const(ubyte)[] key, const(ubyte)[] rsc)
{
    if (key.length != 16 || rsc.length < 6 || !key_requests.push(cast(ubyte)(&c - clients.ptr)))
        return false;
    if (urt_rw_key_add_ccmp(vif, index, id, key.ptr, 16, rsc.ptr))
    {
        --key_requests.count;
        return false;
    }
    ++c.keys;
    await_confirmation();
    return true;
}

void complete(const(ubyte)[6] mac, bool success, ushort reason)
{
    if (success)
        return;
    urt_rw_ap_login_failed(reason);
    if (auto c = find(mac))
        urt_rw_ap_drop(vif, cast(ubyte)(c - clients.ptr));
}

version (BekenRadio) {}
else unittest
{
    import urt.driver.wpa.fourway : FourwayContext, FourwayState, WpaHandshakeReason;

    immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1];
    WifiApConfig cfg;
    cfg.ssid = "fixture";
    cfg.auth = WifiAuth.wpa2_psk;
    cfg.max_clients = max_peers;
    assert(!prepare_security(cfg, ap));
    cfg.password = "test-only";
    assert(prepare_security(cfg, ap));
    scope (exit) clear_security();
    while (!derive_slice()) {}

    static struct Station
    {
    nothrow @nogc:
        ubyte[6] mac;
        FourwayContext sta;
        ubyte[14 + wpa_max_eapol_len] response;
        size_t length;

        void associate(ubyte slot)
        {
            sta.configure(auth.pmk, mac, address, wpa2_psk_ccmp_rsn_ie[]);
            sta.hooks.send_eapol = &reply;
            sta.hooks.install_pairwise_key = (tk) => tk.length == 16;
            sta.hooks.install_group_key = (id, gtk, rsc) => id == 1 && gtk.length == 16;
            sta.begin_association();
            urt_ap_join(0, slot, cast(ubyte)(slot + 3), mac.ptr);
        }

        bool reply(const(ubyte)[] payload)
        {
            response[0 .. 6] = address[];
            response[6 .. 12] = mac[];
            response[12] = 0x88;
            response[13] = 0x8e;
            length = 14 + payload.length;
            response[14 .. length] = payload[];
            return true;
        }

        void exchange()
        {
            assert(outgoing > 14 && packet[0 .. 6] == mac[] && packet[6 .. 12] == address[]);
            assert(packet[12] == 0x88 && packet[13] == 0x8e);
            length = 0;
            assert(sta.handle_eapol(packet[14 .. outgoing]));
            outgoing = 0;
            assert(length > 14 && !permit_rx(response[0 .. length]));
        }

        bool passes()
        {
            ubyte[14] data;
            data[0 .. 6] = mac[];
            data[6 .. 12] = mac[];
            data[12] = 8;
            immutable tx = permit_tx(data[]);
            assert(tx == permit_rx(data[]));
            return tx;
        }
    }
    Station a = Station([2, 0, 0, 0, 0, 2]), b = Station([2, 0, 0, 0, 0, 3]);
    immutable ubyte[14] broadcast = 0xff;
    assert(!a.passes && !permit_tx(broadcast[]));

    // A client can reconnect before the old station ages out.
    foreach (attempt; 0 .. 2)
    {
        installs = opened = 0;
        a.associate(0);
        assert(urt_ap_handshaking(0));
        a.exchange();
        a.exchange();
        assert(a.sta.state == FourwayState.completed && installs == 2 && !failed);
        assert(confirm_key(0) == Confirmed.client && !opened && !a.passes);
        // The station side can rekey while clients come and go.
        expect_uplink_key();
        assert(confirm_key(0) == Confirmed.client && opened == 3 && !a.passes);
        assert(confirm_key(0) == Confirmed.uplink && confirm_key(0) == Confirmed.uplink);
        assert(confirm_port() && a.passes && !confirm_port() && permit_tx(broadcast[]));
        assert(!confirm_by && !urt_ap_handshaking(0));

        // The second client gets its own pairwise key, and the group key stays.
        opened = 0;
        b.associate(1);
        b.exchange();
        b.exchange();
        assert(installs == 3 && a.passes && !b.passes);
        joined = 0;
        assert(confirm_key(0) == Confirmed.client && opened == 4 && confirm_port() && b.passes && joined == 2);

        // One client leaving does not disturb the other, even part way through.
        opened = 0;
        urt_ap_leave(1);
        assert(!b.passes && a.passes);
        b.associate(1);
        b.exchange();
        b.exchange();
        urt_ap_leave(1);
        b.associate(1);
        b.exchange();
        b.exchange();
        assert(confirm_key(0) == Confirmed.client && !opened);
        assert(confirm_key(0) == Confirmed.client && opened == 4 && !b.passes && a.passes);
        urt_ap_leave(1);
        joined = 0;
        assert(confirm_port() && !b.passes && !joined && !confirm_by && !failed);

        urt_ap_leave(0);
        assert(!a.passes && !permit_tx(broadcast[]));
    }

    // A wrong password is refused at the first reply, and a silent client after the last retry.
    a.associate(0);
    a.exchange();
    a.exchange();
    foreach (i; 0 .. 2)
        confirm_key(0);
    confirm_port();
    b.associate(1);
    ubyte[32] wrong = auth.pmk;
    wrong[0] ^= 1;
    b.sta.configure(wrong, b.mac, address, wpa2_psk_ccmp_rsn_ie[]);
    b.sta.begin_association();
    b.exchange();
    assert(dropped == 1 && refusal == WpaHandshakeReason.mic_failed && a.passes && !b.passes && !failed);
    dropped = 0;
    b.associate(1);
    outgoing = 0;
    foreach (i; 1 .. 20)
        auth.tick(i * 2_000_000UL), outgoing = 0;
    assert(dropped == 1 && refusal == WpaHandshakeReason.timeout && a.passes && !failed);

    a.associate(0);
    a.exchange();
    a.exchange();
    assert(confirm_key(1) == Confirmed.failed);
    clear_requests();
    outgoing = 0;
}

version (BekenRadio) {}
else
{
    __gshared ubyte[14 + wpa_max_eapol_len] packet;
    __gshared uint outgoing, installs;
    __gshared ubyte opened, dropped, joined;
    __gshared ushort refusal;

    int urt_rw_transfer(ubyte id, ubyte* data, uint len)
    {
        assert(id == 0 && len <= packet.length && !outgoing);
        packet[0 .. len] = data[0 .. len];
        outgoing = len;
        return 0;
    }

    int urt_rw_key_add_ccmp(ubyte id, ubyte index, ubyte key, const(ubyte)*, ubyte len, const(ubyte)*)
    {
        assert(!id && len == 16 && (index == invalid ? key == 1 : key == 0));
        ++installs;
        return 0;
    }

    int urt_rw_control_port(ubyte index, int open)
    {
        assert(open);
        opened = index;
        return 0;
    }

    void urt_rw_ap_joined(ubyte slot)
    {
        joined |= 1 << slot;
    }

    void urt_rw_ap_login_failed(ushort reason)
    {
        refusal = reason;
    }

    void urt_rw_ap_drop(ubyte, ubyte slot)
    {
        dropped = slot;
        urt_ap_leave(slot);
    }
}
