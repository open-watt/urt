module urt.driver.bk7231.radio_ap;

version (BekenRadio) version = RadioAp;
else version (BK7238) version (unittest) version = RadioAp;
version (RadioAp):

import urt.crypto.pbkdf2 : Pbkdf2Sha1;
import urt.driver.bk7231.timer : mtime_freq_hz;
import urt.driver.wifi : WifiApConfig, WifiAuth;
import urt.driver.wpa.authenticator : WpaApAuthenticatorFor;
import urt.driver.wpa : wpa2_psk_ccmp_rsn_ie, wpa_max_eapol_len;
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
    ubyte ap;
    ubyte keys;
    bool authorized;
}

private enum invalid = ubyte.max;
private enum uplink = invalid - 1;

private struct Security
{
    WpaApAuthenticatorFor!max_peers auth;
    Pbkdf2Sha1 kdf;
    ubyte[63] password;
    ubyte[32] ssid;
    ubyte[6] address;
    bool secured, deriving, group_loaded;
    MonoTime tick_at;
}

private __gshared
{
    Security[max_aps] aps;
    ubyte[max_aps] vifs = invalid;
    Client[max_peers] clients;
    Requests key_requests, port_requests;
    bool failed;
    MonoTime confirm_by;
}

package enum max_aps = 2;
package enum max_peers = 2;  // shared by all access points

void clear_security(ubyte ap)
{
    aps[ap] = Security.init;
    vifs[ap] = invalid;
    foreach (ref c; clients)
        if (c.ap == ap)
            c = Client.init;
}

/// Follows a MAC reset, which discards every outstanding request.
void clear_requests()
{
    key_requests.count = port_requests.count = 0;
    confirm_by = MonoTime.init;
    failed = false;
}

bool prepare_security(ubyte ap, ref const WifiApConfig cfg, const(ubyte)[6] mac)
{
    clear_security(ap);
    if (cfg.auth == WifiAuth.open)
        return true;
    with (aps[ap])
    {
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
}

bool secured(ubyte ap)
    => aps[ap].secured;

bool deriving(ubyte ap)
    => aps[ap].deriving;

bool derive_slice(ubyte ap)
{
    immutable until = getTime() + msecs(4);
    do
    {
        if (aps[ap].kdf.step(8))
        {
            aps[ap].password[] = 0;
            aps[ap].kdf = Pbkdf2Sha1.init;
            aps[ap].deriving = false;
            return true;
        }
    }
    while (getTime() < until);
    return false;
}

/// The MAC has given the access point its interface.
void set_interface(ubyte ap, ubyte vif)
{
    vifs[ap] = vif;
}

MonoTime security_deadline()
{
    MonoTime next = confirm_by;
    foreach (ref a; aps)
        if (a.tick_at && (!next || a.tick_at < next))
            next = a.tick_at;
    return next;
}

bool security_tick(MonoTime now)
{
    if (confirm_by && now >= confirm_by)
        return false;
    foreach (ref a; aps)
    {
        if (!a.tick_at || now < a.tick_at)
            continue;
        a.auth.tick(now.ticks / (mtime_freq_hz / 1_000_000));
        a.tick_at = a.auth.needs_tick() ? now + msecs(100) : MonoTime.init;
    }
    return !failed;
}

bool permit_tx(ubyte ap, const(ubyte)[] frame)
{
    if (!aps[ap].secured)
        return true;
    if (!(frame[0] & 1))
    {
        auto c = find(frame[0 .. 6]);
        return c && c.ap == ap && c.authorized;
    }
    foreach (ref c; clients)
        if (c.ap == ap && c.authorized)
            return true;
    return false;
}

bool permit_rx(ubyte ap, const(ubyte)[6] sender, const(ubyte)[] frame)
{
    if (!aps[ap].secured)
        return true;
    auto c = find(sender);
    if (!c || c.ap != ap)
        return false;
    if (frame[12] != 0x88 || frame[13] != 0x8e)
        return c.authorized;
    aps[ap].auth.handle_eapol(c.mac, frame[14 .. $]);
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
    ubyte ap = 0;
    while (ap < max_aps && vifs[ap] != id)
        ++ap;
    if (failed || ap == max_aps || !aps[ap].secured || aps[ap].deriving)
    {
        failed = true;
        return;
    }
    bool alone = true;
    foreach (ref c; clients)
        alone &= c.station == invalid || c.ap != ap;
    clients[slot] = Client(mac[0 .. 6], station, ap);
    with (aps[ap])
    {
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
}

extern(C) void urt_ap_leave(ubyte slot)
{
    if (clients[slot].station == invalid)
        return;
    aps[clients[slot].ap].auth.station_leave(clients[slot].mac);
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
    void urt_rw_ap_drop(ubyte);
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
    auto c = find(mac);
    if (!c || payload.length > wpa_max_eapol_len)
        return false;
    ubyte[14 + wpa_max_eapol_len] frame = void;
    frame[0 .. 6] = mac[];
    frame[6 .. 12] = aps[c.ap].address[];
    frame[12] = 0x88;
    frame[13] = 0x8e;
    frame[14 .. 14 + payload.length] = payload;
    return !urt_rw_transfer(vifs[c.ap], frame.ptr, cast(uint)(14 + payload.length));
}

bool pairwise(const(ubyte)[6] mac, const(ubyte)[] tk)
{
    immutable ubyte[6] zero = 0;
    auto c = find(mac);
    return c && install(*c, c.station, 0, tk, zero[]);
}

bool group(const(ubyte)[6] mac, ubyte index, const(ubyte)[] gtk, const(ubyte)[] rsc)
{
    auto c = find(mac);
    // The key is common to an access point's clients. Loading it again would restart its packet numbers.
    if (c && !aps[c.ap].group_loaded)
        aps[c.ap].group_loaded = install(*c, invalid, index, gtk, rsc);
    return c && aps[c.ap].group_loaded;
}

bool install(ref Client c, ubyte index, ubyte id, const(ubyte)[] key, const(ubyte)[] rsc)
{
    if (key.length != 16 || rsc.length < 6 || !key_requests.push(cast(ubyte)(&c - clients.ptr)))
        return false;
    if (urt_rw_key_add_ccmp(vifs[c.ap], index, id, key.ptr, 16, rsc.ptr))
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
        urt_rw_ap_drop(cast(ubyte)(c - clients.ptr));
}

version (BekenRadio) {}
else unittest
{
    import urt.driver.wpa.fourway : FourwayContext, FourwayState, WpaHandshakeReason;

    immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1], other = [2, 0, 0, 0, 0, 9];
    WifiApConfig cfg;
    cfg.ssid = "fixture";
    cfg.auth = WifiAuth.wpa2_psk;
    cfg.max_clients = max_peers;
    assert(!prepare_security(0, cfg, ap));
    cfg.password = "test-only";
    foreach (ubyte i; 0 .. max_aps)
    {
        assert(prepare_security(i, cfg, i ? other : ap));
        while (!derive_slice(i)) {}
        set_interface(i, i);
    }
    scope (exit) foreach (ubyte i; 0 .. max_aps) clear_security(i);

    static struct Station
    {
    nothrow @nogc:
        ubyte[6] mac;
        ubyte ap;
        FourwayContext sta;
        ubyte[14 + wpa_max_eapol_len] response;
        size_t length;

        void associate(ubyte slot)
        {
            sta.configure(aps[ap].auth.pmk, mac, aps[ap].address, wpa2_psk_ccmp_rsn_ie[]);
            sta.hooks.send_eapol = &reply;
            sta.hooks.install_pairwise_key = (tk) => tk.length == 16;
            sta.hooks.install_group_key = (id, gtk, rsc) => id == 1 && gtk.length == 16;
            sta.begin_association();
            urt_ap_join(ap, slot, cast(ubyte)(slot + 3), mac.ptr);
        }

        bool reply(const(ubyte)[] payload)
        {
            response[0 .. 6] = aps[ap].address[];
            response[6 .. 12] = mac[];
            response[12] = 0x88;
            response[13] = 0x8e;
            length = 14 + payload.length;
            response[14 .. length] = payload[];
            return true;
        }

        void exchange()
        {
            assert(outgoing > 14 && packet[0 .. 6] == mac[] && packet[6 .. 12] == aps[ap].address[] && sent_on == ap);
            assert(packet[12] == 0x88 && packet[13] == 0x8e);
            length = 0;
            assert(sta.handle_eapol(packet[14 .. outgoing]));
            outgoing = 0;
            assert(length > 14 && !permit_rx(ap, response[6 .. 12], response[0 .. length]));
        }

        bool passes()
        {
            ubyte[14] data;
            data[0 .. 6] = mac[];
            data[6 .. 12] = mac[];
            data[12] = 8;
            immutable tx = permit_tx(ap, data[]);
            assert(tx == permit_rx(ap, data[6 .. 12], data[]));
            return tx;
        }
    }
    Station a = Station([2, 0, 0, 0, 0, 2]), b = Station([2, 0, 0, 0, 0, 3]);
    immutable ubyte[14] broadcast = 0xff;
    assert(!a.passes && !permit_tx(0, broadcast[]));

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
        assert(confirm_port() && a.passes && !confirm_port() && permit_tx(0, broadcast[]));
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
        assert(!a.passes && !permit_tx(0, broadcast[]));
    }

    // A wrong password is refused at the first reply, and a silent client after the last retry.
    a.associate(0);
    a.exchange();
    a.exchange();
    foreach (i; 0 .. 2)
        confirm_key(0);
    confirm_port();
    b.associate(1);
    ubyte[32] wrong = aps[0].auth.pmk;
    wrong[0] ^= 1;
    b.sta.configure(wrong, b.mac, aps[0].address, wpa2_psk_ccmp_rsn_ie[]);
    b.sta.begin_association();
    b.exchange();
    assert(dropped == 1 && refusal == WpaHandshakeReason.mic_failed && a.passes && !b.passes && !failed);
    dropped = 0;
    b.associate(1);
    outgoing = 0;
    foreach (i; 1 .. 20)
        aps[0].auth.tick(i * 2_000_000UL), outgoing = 0;
    assert(dropped == 1 && refusal == WpaHandshakeReason.timeout && a.passes && !failed);

    // Each access point has its own group key, and passes only its own clients.
    installs = joined = 0;
    Station c = Station([2, 0, 0, 0, 0, 4], 1);
    c.associate(1);
    c.exchange();
    c.exchange();
    assert(installs == 2 && a.passes && !c.passes && !permit_tx(1, broadcast[]));
    foreach (i; 0 .. 2)
        confirm_key(0);
    assert(confirm_port() && c.passes && a.passes && joined == 2 && permit_tx(1, broadcast[]));
    c.ap = 0;
    assert(!c.passes);
    c.ap = 1;
    clear_security(1);
    assert(a.passes && clients[1].station == invalid && !failed);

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
    __gshared ubyte opened, dropped, joined, sent_on;
    __gshared ushort refusal;

    int urt_rw_transfer(ubyte id, ubyte* data, uint len)
    {
        assert(len <= packet.length && !outgoing);
        sent_on = id;
        packet[0 .. len] = data[0 .. len];
        outgoing = len;
        return 0;
    }

    int urt_rw_key_add_ccmp(ubyte id, ubyte index, ubyte key, const(ubyte)*, ubyte len, const(ubyte)*)
    {
        assert(len == 16 && (index == invalid ? key == 1 : key == 0));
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

    void urt_rw_ap_drop(ubyte slot)
    {
        dropped = slot;
        urt_ap_leave(slot);
    }
}
