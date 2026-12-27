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

// ME_STA_ADD_CFM supplies the peer index. MM_KEY_ADD_CFM only reports
// status. Keep one association in flight and hold the controlled port
// closed until both CCMP installations have been acknowledged.
private enum invalid = ubyte.max;
private __gshared
{
    WpaApAuthenticator auth;
    Pbkdf2Sha1 kdf;
    ubyte[63] password;
    ubyte[32] ssid;
    ubyte[6] peer, address;
    ubyte vif = invalid;
    ubyte station = invalid;
    ubyte pending;
    bool authorized, opening, failed;
    MonoTime deadline;
}

package __gshared bool secured, deriving;

void clear_security()
{
    auth = WpaApAuthenticator.init;
    kdf = Pbkdf2Sha1.init;
    password[] = 0;
    ssid[] = 0;
    vif = station = invalid;
    pending = 0;
    secured = deriving = authorized = opening = failed = false;
    deadline = MonoTime.init;
}

bool prepare_security(ref const WifiApConfig cfg, const(ubyte)[6] mac)
{
    clear_security();
    if (cfg.auth == WifiAuth.open)
        return true;
    if (cfg.auth != WifiAuth.wpa2_psk || cfg.password.length < 8 || cfg.password.length > password.length ||
        !cfg.ssid.length || cfg.ssid.length > ssid.length || cfg.max_clients > 1)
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

MonoTime security_deadline() => deadline;

bool security_tick(MonoTime now)
{
    if (deadline && now >= deadline)
    {
        if (pending || opening)
            return false;
        auth.tick(now.ticks / (mtime_freq_hz / 1_000_000));
        if (!pending && !opening)
            deadline = auth.needs_tick() ? now + msecs(100) : MonoTime.init;
    }
    return !failed;
}

bool permit_tx(const(ubyte)[] frame)
    => !secured || (authorized && ((frame[0] & 1) || frame[0 .. 6] == peer[]));

bool permit_rx(const(ubyte)[] frame)
{
    if (!secured)
        return true;
    if (station == invalid || frame[6 .. 12] != peer[])
        return false;
    if (frame[12] != 0x88 || frame[13] != 0x8e)
        return authorized;
    auth.handle_eapol(peer, frame[14 .. $]);
    return false;
}

bool confirm_key(ubyte status)
{
    if (status || !pending || failed)
        return false;
    if (--pending)
        return true;
    if (urt_rw_control_port(station, 1))
        return false;
    opening = true;
    deadline = getTime() + seconds(2);
    return true;
}

bool confirm_port()
{
    if (!opening || failed || station == invalid)
        return false;
    opening = false;
    authorized = true;
    deadline = MonoTime.init;
    return true;
}

extern(C) bool urt_ap_accept(const(ubyte)* ies, ushort length)
{
    import urt.driver.bk7231.radio_scan : accepts_psk;
    return accepts_psk(ies[0 .. length]);
}

extern(C) bool urt_ap_handshaking()
{
    return station != invalid && !authorized && !failed;
}

extern(C) void urt_ap_join(ubyte id, ubyte index, const(ubyte)* mac)
{
    if (failed || station != invalid || pending || opening || !secured || deriving)
    {
        failed = true;
        return;
    }
    station = index;
    vif = id;
    peer[] = mac[0 .. 6];
    // The sole client gets a fresh group key on each association.
    if (!auth.configure_pmk(auth.pmk, address, wpa2_psk_ccmp_rsn_ie[]).succeeded || !auth.station_join(peer))
        failed = true;
    deadline = getTime() + msecs(100);
}

extern(C) void urt_ap_leave()
{
    if (station == invalid)
        return;
    auth.station_leave(peer);
    authorized = false;
    station = invalid;
    if (pending || opening)
        failed = true;
    deadline = MonoTime.init;
}

private:

version (BekenRadio) extern(C)
{
    int urt_rw_transfer(ubyte, ubyte*, uint);
    int urt_rw_key_add_ccmp(ubyte, ubyte, ubyte, const(ubyte)*, ubyte, const(ubyte)*);
    int urt_rw_control_port(ubyte, int);
}

bool send(const(ubyte)[6] mac, const(ubyte)[] payload)
{
    if (mac != peer || payload.length > wpa_max_eapol_len)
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
    return mac == peer && !pending && install(station, 0, tk, zero[]);
}

bool group(const(ubyte)[6] mac, ubyte index, const(ubyte)[] gtk, const(ubyte)[] rsc)
    => mac == peer && pending == 1 && install(invalid, index, gtk, rsc);

bool install(ubyte index, ubyte id, const(ubyte)[] key, const(ubyte)[] rsc)
{
    if (key.length != 16 || rsc.length < 6 || urt_rw_key_add_ccmp(vif, index, id, key.ptr, 16, rsc.ptr))
        return false;
    ++pending;
    deadline = getTime() + seconds(2);
    return true;
}

void complete(const(ubyte)[6] mac, bool success, ushort)
{
    if (!success || mac != peer || pending != 2)
        failed = true;
}

version (BekenRadio) {}
else unittest
{
    import urt.driver.wpa.fourway : FourwayContext, FourwayState;

    immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1];
    immutable ubyte[6] client = [2, 0, 0, 0, 0, 2];
    WifiApConfig cfg;
    cfg.ssid = "fixture";
    cfg.auth = WifiAuth.wpa2_psk;
    cfg.max_clients = 1;
    assert(!prepare_security(cfg, ap));
    cfg.password = "test-only";
    assert(prepare_security(cfg, ap));
    scope (exit) clear_security();
    while (!derive_slice()) {}
    ubyte[14] data;
    data[0 .. 6] = client[];
    data[6 .. 12] = client[];
    data[12] = 8;
    assert(!permit_tx(data[]) && !permit_rx(data[]));

    FourwayContext sta;
    sta.configure(auth.pmk, client, ap, wpa2_psk_ccmp_rsn_ie[]);
    static struct Station
    {
        ubyte[14 + wpa_max_eapol_len] response;
        size_t length;

        bool reply(const(ubyte)[] payload) nothrow @nogc
        {
            response[0 .. 6] = address[];
            response[6 .. 12] = peer[];
            response[12] = 0x88;
            response[13] = 0x8e;
            length = 14 + payload.length;
            response[14 .. length] = payload[];
            return true;
        }

        bool pair(const(ubyte)[] tk) nothrow @nogc => tk.length == 16;
        bool install_group(ubyte id, const(ubyte)[] gtk, const(ubyte)[] rsc) nothrow @nogc
            => id == 1 && gtk.length == 16;
    }
    Station fixture;
    sta.hooks.send_eapol = &fixture.reply;
    sta.hooks.install_pairwise_key = &fixture.pair;
    sta.hooks.install_group_key = &fixture.install_group;
    // A client can reconnect before the old station ages out.
    foreach (attempt; 0 .. 2)
    {
        data[6 .. 12] = client[];
        sta.begin_association();
        urt_ap_join(0, 3, client.ptr);
        assert(urt_ap_handshaking() && !permit_tx(data[]) && !permit_rx(data[]));
        foreach (i; 0 .. 2)
        {
            assert(outgoing > 14 && packet[0 .. 6] == client[] && packet[6 .. 12] == ap[]);
            assert(packet[12] == 0x88 && packet[13] == 0x8e);
            fixture.length = 0;
            assert(sta.handle_eapol(packet[14 .. outgoing]));
            outgoing = 0;
            assert(fixture.length > 14 && !permit_rx(fixture.response[0 .. fixture.length]));
        }
        assert(sta.state == FourwayState.completed && pending == 2 && !failed);
        assert(!permit_tx(data[]) && !permit_rx(data[]));
        assert(confirm_key(0) && !opening && confirm_key(0) && opening);
        assert(!permit_tx(data[]) && !permit_rx(data[]));
        assert(confirm_port() && permit_tx(data[]) && permit_rx(data[]));
        assert(!urt_ap_handshaking());
        data[11] = 4;
        assert(!permit_rx(data[]));
        urt_ap_leave();
        assert(!permit_tx(data[]) && !confirm_port());
    }
}

version (BekenRadio) {}
else
{
    __gshared ubyte[14 + wpa_max_eapol_len] packet;
    __gshared uint outgoing;

    int urt_rw_transfer(ubyte id, ubyte* data, uint len)
    {
        assert(id == 0 && len <= packet.length && !outgoing);
        packet[0 .. len] = data[0 .. len];
        outgoing = len;
        return 0;
    }

    int urt_rw_key_add_ccmp(ubyte id, ubyte index, ubyte key, const(ubyte)*, ubyte len, const(ubyte)*)
    {
        assert(!id && len == 16 && (pending ? index == invalid && key == 1 : index == 3 && !key));
        return 0;
    }

    int urt_rw_control_port(ubyte index, int open)
    {
        assert(index == 3 && open && !pending && !authorized);
        return 0;
    }
}
