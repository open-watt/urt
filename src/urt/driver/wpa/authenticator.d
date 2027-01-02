// WPA2-PSK AP authenticator: the multi-station manager for one BSS. Owns the
// PMK (from the passphrase) and the group key, and routes EAPOL frames to a
// pool of per-station FourwayAuthContext handshakes (urt.driver.wpa.fourway)
// keyed by STA MAC. Driver adapters (Linux nl80211_ap, BL808) own a singleton
// WpaApAuthenticator and translate its hooks to their key-install / TX paths.
//
// The mirror of WpaStaSupplicant on the STA side. WPA2-PSK / CCMP only.
module urt.driver.wpa.authenticator;

import urt.crypto.random : crypto_random_bytes;
import urt.result : Result, InternalResult;

import urt.driver.wpa.crypto : wpa_pmk_len;
import urt.driver.wpa.eapol : eapol_key_rsc_len;
import urt.driver.wpa.fourway : FourwayAuthContext, wpa_gtk_max_len;

nothrow @nogc:


enum size_t wpa_gtk_len_ccmp = 16;


// Driver-facing hook set: function pointers, mirroring WpaSupplicantHooks on the
// STA side. The manager adapts these into each station's FourwayAuthHooks
// delegates.
struct WpaApHooks
{
    bool function(const(ubyte)[6] sta, const(ubyte)[] eapol_payload) nothrow @nogc send_eapol;
    bool function(const(ubyte)[6] sta, const(ubyte)[] tk) nothrow @nogc install_pairwise_key;
    bool function(const(ubyte)[6] sta, ubyte key_idx, const(ubyte)[] gtk, const(ubyte)[] rsc) nothrow @nogc install_group_key;
    void function(const(ubyte)[6] sta, bool success, ushort reason) nothrow @nogc handshake_complete;
}


// One station's handshake, and the authenticator that it belongs to.
struct WpaApStation
{
    FourwayAuthContext handshake;
    const(void)* owner;
}

// Multi-station authenticator for one BSS. Owns the PMK (from the passphrase)
// and the group key, and routes EAPOL frames to per-station contexts by MAC.
// max_stations_ bounds concurrent associations; the driver enforces its own
// max_clients on top of this. With zero the driver supplies the list of
// stations, which several access points can share. Every station has to leave
// before such an authenticator is reset, or its place stays taken.
struct WpaApAuthenticatorFor(size_t max_stations_)
{
    enum size_t max_stations = max_stations_;

    WpaApHooks hooks;
    static if (max_stations)
        WpaApStation[max_stations] stations;
    else
        WpaApStation[] stations;

    ubyte[wpa_pmk_len] pmk;
    bool have_pmk;
    ubyte[6] ap_mac;
    const(ubyte)[] ap_rsn_ie;
    ubyte[wpa_gtk_max_len] gtk;
    size_t gtk_len;
    ubyte gtk_key_id;
    ubyte[eapol_key_rsc_len] gtk_rsc;

nothrow @nogc:

    // Compute the PMK from passphrase+SSID and generate the BSS group key.
    // ap_rsn_ie must stay valid for the lifetime of the authenticator.
    Result configure(const(char)[] passphrase, const(char)[] ssid,
                     const(ubyte)[6] ap_mac_, const(ubyte)[] ap_rsn_ie_)
    {
        import urt.crypto.pbkdf2 : wpa2_psk_to_pmk;

        have_pmk = false;
        ubyte[wpa_pmk_len] derived;
        auto r = wpa2_psk_to_pmk(passphrase, ssid, derived);
        if (!r)
            return r;
        return configure_pmk(derived, ap_mac_, ap_rsn_ie_);
    }

    // As configure(), for drivers that derive the PMK in slices to avoid a stall.
    Result configure_pmk(ref const ubyte[wpa_pmk_len] pmk_, const(ubyte)[6] ap_mac_, const(ubyte)[] ap_rsn_ie_)
    {
        have_pmk = false;
        pmk = pmk_;
        ap_mac = ap_mac_;
        ap_rsn_ie = ap_rsn_ie_;
        gtk_key_id = 1;
        gtk_rsc[] = 0;
        gtk_len = wpa_gtk_len_ccmp;
        if (!crypto_random_bytes(gtk[0 .. gtk_len]).succeeded)
            return InternalResult.failed;

        have_pmk = true;
        return Result.success;
    }

    // A station associated -> arm and kick off its 4-way handshake.
    bool station_join(const(ubyte)[6] sta_mac)
    {
        if (!have_pmk)
            return false;
        auto station = find(sta_mac);
        if (!station)
            station = vacant();
        if (!station)
            return false;

        *station = WpaApStation(FourwayAuthContext.init, &this);
        auto c = &station.handshake;
        c.hooks.send_eapol = &fwd_send_eapol;
        c.hooks.install_pairwise_key = &fwd_install_pairwise;
        c.hooks.install_group_key = &fwd_install_group;
        c.hooks.handshake_complete = &fwd_complete;
        c.configure(pmk, ap_mac, sta_mac, ap_rsn_ie, gtk[0 .. gtk_len], gtk_key_id, gtk_rsc);
        return c.begin();
    }

    // Forgets a station. True if it had completed its handshake.
    bool station_leave(const(ubyte)[6] sta_mac)
    {
        import urt.driver.wpa.fourway : FourwayAuthState;
        auto station = find(sta_mac);
        if (!station)
            return false;
        const completed = station.handshake.state == FourwayAuthState.completed;
        *station = WpaApStation.init;
        return completed;
    }

    bool handle_eapol(const(ubyte)[6] sta_mac, const(ubyte)[] frame)
    {
        auto station = find(sta_mac);
        return station && station.handshake.handle_eapol(frame);
    }

    void tick(ulong now_us)
    {
        foreach (ref s; stations)
            if (s.owner is &this)
                s.handshake.tick(now_us);
    }

    bool needs_tick() const pure
    {
        import urt.driver.wpa.fourway : FourwayAuthState;
        foreach (ref s; stations)
            if (s.owner is &this && (s.handshake.state == FourwayAuthState.awaiting_msg2 || s.handshake.state == FourwayAuthState.awaiting_msg4))
                return true;
        return false;
    }

    /// When `tick` next has work, on its clock. ulong.max if no login is in progress.
    ulong next_tick() const pure
    {
        ulong next = ulong.max;
        foreach (ref s; stations)
            if (s.owner is &this && s.handshake.next_tick < next)
                next = s.handshake.next_tick;
        return next;
    }

private:

    // Adapt the per-station delegate hooks onto the driver function pointers.
    bool fwd_send_eapol(const(ubyte)[6] sta, const(ubyte)[] eapol)
        => hooks.send_eapol !is null && hooks.send_eapol(sta, eapol);
    bool fwd_install_pairwise(const(ubyte)[6] sta, const(ubyte)[] tk)
        => hooks.install_pairwise_key !is null && hooks.install_pairwise_key(sta, tk);
    bool fwd_install_group(const(ubyte)[6] sta, ubyte key_idx, const(ubyte)[] gtk, const(ubyte)[] rsc)
        => hooks.install_group_key !is null && hooks.install_group_key(sta, key_idx, gtk, rsc);
    void fwd_complete(const(ubyte)[6] sta, bool success, ushort reason)
    {
        if (hooks.handshake_complete !is null)
            hooks.handshake_complete(sta, success, reason);
    }

    WpaApStation* find(const(ubyte)[6] mac) return
    {
        foreach (ref s; stations)
            if (s.owner is &this && s.handshake.sta_mac == mac)
                return &s;
        return null;
    }

    WpaApStation* vacant() return
    {
        foreach (ref s; stations)
            if (!s.owner)
                return &s;
        return null;
    }
}

version (BK7258)
    alias WpaApAuthenticator = WpaApAuthenticatorFor!4; // all that the radio takes
else version (BekenNative)
    alias WpaApAuthenticator = WpaApAuthenticatorFor!2;
else
    alias WpaApAuthenticator = WpaApAuthenticatorFor!8; // sized for a small embedded AP

unittest
{
    import urt.driver.wpa.fourway : FourwayAuthState;

    WpaApAuthenticator a;
    a.hooks.send_eapol = (const(ubyte)[6] sta, const(ubyte)[] eapol) => true;
    static immutable ubyte[6] ap = [2, 0, 0, 0, 0, 1], sta = [2, 0, 0, 0, 0, 2];
    static immutable ubyte[22] rsn = [0x30, 20, 1, 0, 0, 0x0f, 0xac, 4, 1, 0, 0, 0x0f, 0xac, 4, 1, 0, 0, 0x0f, 0xac, 2, 0, 0];
    ubyte[32] pmk = 7;
    assert(a.configure_pmk(pmk, ap, rsn).succeeded);

    // Only a station that finished its handshake counts as having been here.
    assert(!a.station_leave(sta));
    assert(a.station_join(sta) && a.needs_tick && !a.station_leave(sta) && !a.needs_tick);
    a.station_join(sta);
    a.tick(1000);
    assert(a.next_tick > 1000 && a.next_tick != ulong.max);
    a.stations[0].handshake.state = FourwayAuthState.completed;
    assert(a.next_tick == ulong.max);
    assert(a.station_leave(sta) && !a.station_leave(sta));
}

unittest
{
    // Two access points share two places.
    WpaApStation[2] places;
    WpaApAuthenticatorFor!0[2] aps;
    static immutable ubyte[6] mac = [2, 0, 0, 0, 0, 1];
    static immutable ubyte[22] rsn = [0x30, 20, 1, 0, 0, 0x0f, 0xac, 4, 1, 0, 0, 0x0f, 0xac, 4, 1, 0, 0, 0x0f, 0xac, 2, 0, 0];
    ubyte[32] pmk = 7;
    foreach (ref a; aps)
    {
        a.stations = places[];
        a.hooks.send_eapol = (const(ubyte)[6] sta, const(ubyte)[] eapol) => true;
        assert(a.configure_pmk(pmk, mac, rsn).succeeded);
    }
    static immutable ubyte[6] one = [2, 0, 0, 0, 0, 2], two = [2, 0, 0, 0, 0, 3];
    assert(aps[0].station_join(one) && aps[1].station_join(one) && !aps[0].station_join(two));
    aps[0].station_leave(one);
    assert(!aps[0].needs_tick && aps[1].needs_tick && aps[1].station_join(two));
}
