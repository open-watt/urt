/// WPA2 for the Realtek driver, using uRT's supplicant and authenticator.
///
/// The SDK's rtw_psk.o normally runs the four-way handshake inside the driver, and rtw_sae.o the
/// WPA3 login. This module defines the symbols the rest of the driver needs from those objects, so
/// the linker never pulls them in. The driver still selects ciphers, passes EAPOL frames and encrypts; the keys come from here.
module urt.driver.ameba.wlan_wpa;

version (AmebaD):

import urt.crypto.pbkdf2 : Pbkdf2Sha1;
import urt.driver.ameba.wlan_control : now_ms;
import urt.driver.ameba.wlan_packets : wlan_send;
import urt.driver.ameba.wlan_station : wlan_netif;
import urt.driver.wifi : WifiStaConfig;
import urt.driver.wpa.authenticator : WpaApAuthenticator;
import urt.driver.wpa.fourway : WpaHandshakeReason, wpa_handshake_reason_message;
import urt.driver.wpa.supplicant : WpaStaSupplicant, WpaSupplicantState;
import urt.log : writeWarning;

nothrow @nogc:
package:

/// PBKDF2 iterations between yields, about 5 ms.
enum uint pmk_slice = 32;

/// The strings must stay valid until `sta_wpa_derive` returns true.
bool sta_wpa_begin(const(char)[] ssid, const(char)[] password)
{
    WifiStaConfig cfg;
    cfg.ssid = ssid;
    cfg.password = password;
    sta_queue = Queue.init;
    sta_ie_length = 0;
    sta_done = false;
    sta_reason = 0;
    supplicant.hooks.send_eapol = &sta_send;
    supplicant.hooks.install_pairwise_key = &sta_pairwise;
    supplicant.hooks.install_group_key = &sta_group;
    supplicant.hooks.auth_done = &sta_finished;
    if (auto a = adapter(0))
        a[pmf_mode] = 0; // The supplicant does not implement protected management frames.
    return supplicant.configure_deferred(cfg).succeeded;
}

/// Runs one slice of the key derivation, and returns true when it has finished.
bool sta_wpa_derive()
    => supplicant.pmk_step(pmk_slice);

/// Handles waiting frames, including group key updates once connected.
void sta_wpa_service()
{
    Item* item;
    while ((item = sta_queue.front) !is null)
    {
        if (item.length)
            supplicant.receive_eapol(item.frame[0 .. item.length]);
        else
            supplicant.associated(item.mac);
        sta_queue.pop();
    }
}

bool sta_wpa_pending()
    => sta_queue.used != 0;

bool sta_wpa_done()
    => sta_done;

/// Why the handshake failed, or null.
string sta_wpa_failure()
    => sta_reason ? cast(string)wpa_handshake_reason_message(sta_reason) : null;

void sta_wpa_end()
{
    supplicant.hooks.auth_done = null;
    supplicant.disconnected(0);
    supplicant = WpaStaSupplicant.init;
    sta_queue = Queue.init;
    sta_done = false;
}

alias ApWpaNotify = void function(const(ubyte)[6] station, bool success) nothrow @nogc;

/// The strings must stay valid until `ap_wpa_derive` returns true.
bool ap_wpa_begin(const(char)[] ssid, const(char)[] password)
{
    ap_queue = Queue.init;
    ap_ie_length = 0;
    group_loaded = false;
    if (auto a = adapter(1))
        a[pmf_mode] = 0;
    return ap_kdf.begin(cast(const(ubyte)[])password, cast(const(ubyte)[])ssid, 4096, ap_pmk[]).succeeded;
}

bool ap_wpa_derive()
    => ap_kdf.step(pmk_slice);

/// Call once the driver has built its beacon, which fixes the security element.
bool ap_wpa_start(ApWpaNotify notify)
{
    ap_notify = notify;
    authenticator.hooks.send_eapol = &ap_send;
    authenticator.hooks.install_pairwise_key = &ap_pairwise;
    authenticator.hooks.install_group_key = &ap_group;
    authenticator.hooks.handshake_complete = &ap_finished;
    const ok = ap_ie_length &&
        authenticator.configure_pmk(ap_pmk, wlan_netif[1].mac, ap_ie[0 .. ap_ie_length]).succeeded;
    ap_pmk[] = 0;
    return ok;
}

void ap_wpa_service()
{
    Item* item;
    while ((item = ap_queue.front) !is null)
    {
        if (item.length)
            authenticator.handle_eapol(item.mac, item.frame[0 .. item.length]);
        else if (!authenticator.station_join(item.mac))
            ap_finished(item.mac, false, WpaHandshakeReason.tx_failed);
        ap_queue.pop();
    }
    if (authenticator.needs_tick)
        authenticator.tick(now_ms() * 1000);
}

bool ap_wpa_pending()
    => ap_queue.used != 0;

/// When `ap_wpa_service` next has to send something again, in ms, or ulong.max.
ulong ap_wpa_due()
    => authenticator.next_tick == ulong.max ? ulong.max : authenticator.next_tick / 1000 + 1;

/// True if the station had logged in.
bool ap_wpa_leave(const(ubyte)[6] station)
    => authenticator.station_leave(station);

void ap_wpa_end()
{
    authenticator = WpaApAuthenticator.init;
    ap_kdf = Pbkdf2Sha1.init;
    ap_pmk[] = 0;
    ap_queue = Queue.init;
}

private:

__gshared WpaStaSupplicant supplicant;
__gshared ubyte[64] sta_ie;
__gshared size_t sta_ie_length;
__gshared bool sta_done;
__gshared ushort sta_reason;

__gshared WpaApAuthenticator authenticator;
__gshared Pbkdf2Sha1 ap_kdf;
__gshared ubyte[32] ap_pmk;
__gshared ubyte[64] ap_ie;
__gshared size_t ap_ie_length;
__gshared bool group_loaded;
__gshared ApWpaNotify ap_notify;

// The driver calls from its receive task, whose stack is small. The control fibres do the work.
struct Item
{
    ubyte[6] mac;
    ushort length; // 0 marks a new association
    ubyte[256] frame;
}
struct Queue
{
nothrow @nogc:
    Item[4] items;
    uint first, used;

    Item* front()
        => used ? &items[first] : null;

    void pop()
    {
        first = (first + 1) % items.length;
        --used;
    }

    // A dropped frame is sent again by the peer or by the authenticator's timer.
    void push(const(ubyte)[6] mac, const(ubyte)[] frame)
    {
        if (used == items.length || frame.length > Item.frame.length)
            return;
        auto item = &items[(first + used++) % items.length];
        item.mac = mac;
        item.length = cast(ushort)frame.length;
        item.frame[0 .. frame.length] = frame[];
    }
}
__gshared Queue sta_queue, ap_queue;

// Offsets into the pinned driver's structures, read from its own key code in rtw_psk.o.
enum uint fw_state = 0x10, station_table = 0xf98, security = 0x1070, pmf_mode = 0x14dc, psk_states = 0x1a04;
enum uint fw_ap = 0x10; // WIFI_AP_STATE
enum uint sta_camid = 0xeb, sta_mac = 0xec, sta_aid = 0xf2, sta_blocked = 0x148, sta_privacy = 0x14c,
    sta_key = 0x190, sta_packets = 0x1b0, sta_keyed = 0x57c, sta_expired = 0x594;
enum uint psk_state = 0, psk_frame = 0x144, psk_length = 0x148, psk_waiting = 0x380, psk_connected = 0x384;
enum uint group_cipher = 0x9c, group_index = 0xa4, group_keys = 0xa8, group_replay = 0x230, group_installed = 0x535;
enum uint aes = 4, handshake_done = 3, first_station_cam = 3;

ref uint word(ubyte* base, uint offset)
    => *cast(uint*)(base + offset);

ref ubyte* pointer(ubyte* base, uint offset)
    => *cast(ubyte**)(base + offset);

package ubyte* adapter(int index)
{
    // rltk_wlan_info[index].device.priv.adapter
    auto device = cast(ubyte*)rltk_wlan_info[index * 7];
    auto priv = device ? pointer(device, 0x10) : null;
    return priv ? pointer(priv, 0) : null;
}

ubyte* station(ubyte* a, const(ubyte)[6] mac)
    => a ? rtw_get_stainfo(a + station_table, mac.ptr) : null;

ubyte* handshake(ubyte* a, ubyte* sta)
{
    // The station interface keeps its one peer in the first slot.
    const aid = is_ap(a) ? *cast(ushort*)(sta + sta_aid) : 1;
    return aid ? pointer(a, psk_states + aid * 4) : null;
}

bool is_ap(ubyte* a)
    => (word(a, fw_state) & fw_ap) != 0;

bool send(int index, const(ubyte)[6] peer, const(ubyte)[] eapol)
{
    ubyte[14 + 256] frame = void;
    if (eapol.length > frame.length - 14)
        return false;
    frame[0 .. 6] = peer[];
    frame[6 .. 12] = wlan_netif[index].mac[];
    frame[12] = 0x88;
    frame[13] = 0x8e;
    frame[14 .. 14 + eapol.length] = eapol[];
    return wlan_send(index, frame[0 .. 14 + eapol.length]);
}

bool load_pairwise(ubyte* a, const(ubyte)[6] peer, const(ubyte)[] key)
{
    auto sta = station(a, peer);
    if (!sta || key.length != 16)
        return false;
    word(sta, sta_privacy) = aes;
    sta[sta_key .. sta_key + 16] = key[];
    number_packets(sta);
    if (!rtw_setstakey_cmd(a, sta, 1))
        return false;
    if (auto broadcast = rtw_get_bcmc_stainfo(a))
        word(broadcast, sta_privacy) = aes;
    sta[sta_keyed] = 1;
    word(sta, sta_blocked) = 0;
    if (auto h = handshake(a, sta))
    {
        // The AP then forwards between its stations, and the station may use power saving.
        word(h, psk_state) = handshake_done;
        word(h, psk_connected) = 1;
    }
    return true;
}

// The driver sends the number and then counts up. Receivers take 0 for a repeat.
void number_packets(ubyte* sta)
{
    word(sta, sta_packets) = 1;
    word(sta, sta_packets + 4) = 0;
}

bool load_group(ubyte* a, ubyte index, const(ubyte)[] key)
{
    if (!a || key.length != 16 || index < 1 || index > 3)
        return false;
    auto s = a + security;
    if (word(s, group_cipher) != aes)
        return false;
    s[group_keys + index * 32 .. group_keys + index * 32 + 16] = key[];
    word(s, group_replay + index * 8) = uint.max; // no frame received with this key yet
    word(s, group_replay + index * 8 + 4) = uint.max;
    word(s, group_index) = index;
    s[group_installed] = 1;
    if (is_ap(a))
        if (auto broadcast = rtw_get_bcmc_stainfo(a))
            number_packets(broadcast);
    return rtw_set_key(a, s, index, 1) != 0;
}

bool sta_send(const(ubyte)[] eapol)
    => send(0, supplicant.profile.bssid, eapol);

bool sta_pairwise(const(ubyte)[] key, const(ubyte)[] rsc)
    => load_pairwise(adapter(0), supplicant.profile.bssid, key);

bool sta_group(ubyte index, const(ubyte)[] key, const(ubyte)[] rsc)
    => load_group(adapter(0), index, key);

bool sta_finished(ushort reason)
{
    sta_done = reason == 0;
    sta_reason = reason;
    if (sta_done)
        rtw_coex_wifi_info_update(adapter(0), 9);
    return true;
}

bool ap_send(const(ubyte)[6] peer, const(ubyte)[] eapol)
    => send(1, peer, eapol);

bool ap_pairwise(const(ubyte)[6] peer, const(ubyte)[] key)
    => load_pairwise(adapter(1), peer, key);

bool ap_group(const(ubyte)[6] peer, ubyte index, const(ubyte)[] key, const(ubyte)[] rsc)
{
    // The key is common to all stations. Loading it again would restart its packet numbers.
    if (!group_loaded)
        group_loaded = load_group(adapter(1), index, key);
    return group_loaded;
}

void ap_finished(const(ubyte)[6] peer, bool success, ushort reason)
{
    if (!success)
    {
        enum ushort mic_failure = 14, fourway_timeout = 15;
        writeWarning("AP refused a client. ", wpa_handshake_reason_message(reason));
        auto a = adapter(1);
        if (a)
            issue_deauth(a, peer.ptr, reason == WpaHandshakeReason.mic_failed ? mic_failure : fourway_timeout);
        if (auto sta = station(a, peer))
            word(sta, sta_expired) = 1;
    }
    if (ap_notify)
        ap_notify(peer, success);
}

// Reduces an access point's RSN element to the one suite of each kind that uRT implements.
size_t reduce(ubyte[] ie)
{
    static immutable ubyte[4] ccmp = [0, 0x0f, 0xac, 4], psk = [0, 0x0f, 0xac, 2];

    static bool offers(const(ubyte)[] list, ref const ubyte[4] suite)
    {
        for (; list.length >= 4; list = list[4 .. $])
            if (list[0 .. 4] == suite)
                return true;
        return false;
    }

    if (ie.length < 22 || ie[0] != 0x30)
        return ie.length;
    size_t at = 8;
    const pairwise = ie[at] | ie[at + 1] << 8;
    at += 2;
    if (pairwise > 8 || at + pairwise * 4 + 2 > ie.length)
        return ie.length;
    const ciphers_ok = offers(ie[at .. at + pairwise * 4], ccmp);
    at += pairwise * 4;
    const logins = ie[at] | ie[at + 1] << 8;
    at += 2;
    if (logins > 8 || at + logins * 4 + 2 > ie.length)
        return ie.length;
    if (!ciphers_ok || !offers(ie[at .. at + logins * 4], psk))
        return ie.length;
    at += logins * 4;
    const ubyte[2] capabilities = ie[at .. at + 2];

    ie[1] = 20;
    ie[8] = 1;
    ie[9] = 0;
    ie[10 .. 14] = ccmp;
    ie[14] = 1;
    ie[15] = 0;
    ie[16 .. 20] = psk;
    ie[20 .. 22] = capabilities;
    return 22;
}

extern(C):

// Replacements for rtw_psk.o. The first argument is always the driver's adapter.

/// The final RSN element. The station's goes into message 2, the access point's into message 3.
void psk_init(ubyte* a, ubyte* ie, int)
{
    if (!a || !ie || ie[0] != 0x30 || ie[1] + 2 > sta_ie.length)
        return;
    const length = ie[1] + 2;
    if (!is_ap(a))
    {
        sta_ie[0 .. length] = ie[0 .. length];
        sta_ie_length = length;
        supplicant.begin_association(wlan_netif[0].mac, sta_ie[0 .. length]);
        return;
    }
    // The driver claims to support protected management frames. The beacon is built from this
    // buffer after we return, so withdraw the claim.
    if (length >= 22)
        ie[length - 2] &= 0x3f;
    ap_ie[0 .. length] = ie[0 .. length];
    ap_ie_length = length;
}

void psk_derive(ubyte*, ubyte*, ubyte*) {}

void init_wpa_sta_info(ubyte* a, ubyte* sta)
{
    auto h = a && sta ? handshake(a, sta) : null;
    if (!h)
        return;
    word(h, psk_state) = 0;
    word(h, psk_connected) = 0;
    word(h, psk_waiting) = 1; // Otherwise every login frame costs the station a 100 ms delay.
    if (is_ap(a))
    {
        rtw_clearstakey_cmd(a, sta, cast(ubyte)(sta[sta_camid] + first_station_cam), 1);
        word(sta, sta_blocked) = 1;
    }
}

/// The station has associated.
void WaitFourWayMsg(ubyte* a, ubyte* sta)
{
    if (!a || !sta || is_ap(a))
        return;
    init_wpa_sta_info(a, sta);
    sta_queue = Queue.init;
    sta_queue.push(sta[sta_mac .. sta_mac + 6][0 .. 6], null);
}

/// A station has associated with the access point.
void SendEAPOL(ubyte*, ubyte* sta, int)
{
    ap_queue.push(sta[sta_mac .. sta_mac + 6][0 .. 6], null);
}

void ClientEAPOLKeyRecvd(ubyte* a, ubyte* sta)
{
    take_frame(a, sta, sta_queue);
}

void EAPOLKeyRecvd(ubyte* a, ubyte* sta)
{
    take_frame(a, sta, ap_queue);
}

// The driver leaves the Ethernet frame in the handshake record.
private extern(D) void take_frame(ubyte* a, ubyte* sta, ref Queue queue)
{
    auto h = handshake(a, sta);
    if (!h)
        return;
    const length = word(h, psk_length);
    if (length > 14 && length <= 14 + Item.frame.length)
        queue.push(sta[sta_mac .. sta_mac + 6][0 .. 6], pointer(h, psk_frame)[14 .. length]);
}

int psk_strip_rsn_pairwise(ubyte* ie, int length)
    => ie && length > 0 ? cast(int)reduce(ie[0 .. length]) : length;
int psk_strip_rsn_akmp(ubyte*, ubyte*, int length, int)
    => length;
int psk_strip_pmkid(ubyte*, int length)
    => length;
int psk_strip_wpa_pairwise(ubyte*, int length)
    => length;

// Replacements for rtw_sae.o. Without an instance the driver refuses SAE authentication.
void* rtw_sae_allocate_instance(ubyte*)
    => null;
void rtw_sae_free_instance(ubyte*, ubyte*, void*) {}
int rtw_sae_handle_auth(ubyte*, ubyte*, void*, ubyte*, uint, uint, uint, uint)
    => -1;
int rtw_sae_generate_commit_msg(void*, ubyte*, ubyte*, ubyte*)
    => -1;
void rtw_sae_prepare_commit(void*, ubyte*, uint*, uint, uint) {}
void rtw_sae_prepare_confirm(void*, ubyte*, uint*, uint) {}
void rtw_sae_set_state(void*, uint, ubyte) {}
void rtw_sae_del_event(void*) {}
int rtw_sae_check_big_sync(void*)
    => 0;
void rtw_sae_timer_ap_hdl(void*) {}

// SAE and TKIP are not supported.
void set_wpa_global_PSK(uint, ubyte*) {}
void tkip_send_mic_failure_report(ubyte*) {}

__gshared ubyte[72] psk_essid;
__gshared ubyte[258] psk_passphrase;
__gshared ubyte[65] psk_passphrase64;
__gshared ubyte gk_rekey;
__gshared uint gk_rekey_time;
extern __gshared void*[14] rltk_wlan_info; // two records of 28 bytes

ubyte* rtw_get_stainfo(void* table, const(ubyte)* mac);
ubyte* rtw_get_bcmc_stainfo(ubyte* a);
ubyte rtw_setstakey_cmd(ubyte* a, ubyte* sta, ubyte unicast);
ubyte rtw_clearstakey_cmd(ubyte* a, ubyte* sta, ubyte entry, ubyte enqueue);
int rtw_set_key(ubyte* a, void* security, int index, ubyte set_tx);
int issue_deauth(ubyte* a, const(ubyte)* peer, uint reason);
void rtw_coex_wifi_info_update(ubyte* a, ubyte state);
