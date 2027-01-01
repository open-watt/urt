// An open access point on the low-level half of libwifi.a.
//
// The linker takes a file from libwifi.a only for symbols nobody else defines. This module defines every symbol
// the low-level files need from the station and access point files, so none of those are linked.
// The host still talks to it with the library's own messages. Everything here runs in the library's task.
module urt.driver.bl808_m0.wifi_mac;

version (BL808_M0):
version (BL808_OwnMac):

import urt.driver.bl808_m0.wifi : receive_frame;
import urt.driver.bl808_m0.wifi_lmac;
import urt.driver.bl808_m0.wifi_wpa : wpa_funcs;
import urt.driver.riscv.csr : irq_disable, irq_enable;
import urt.driver.wpa.beacon;
import urt.driver.wpa.mlme;

nothrow @nogc:


// Symbols the low-level files read or call
extern(C):

__gshared ubyte[52] sm_env;
__gshared ApTable apm_env;
__gshared const(wpa_funcs)* wpa_cbs;
__gshared const(void)* wps_cbs;
__gshared ReceiveEnv rxu_cntrl_env;
__gshared uint mac_payload_offset;

__gshared ubyte[4] scanu_state;
__gshared ubyte[4] me_state;
__gshared ubyte[4] sm_state;
__gshared ubyte[4] apm_state;
__gshared ubyte[4] bam_state;
__gshared ubyte[4] cfg_state;

immutable HandlerTable[2] scanu_state_handler;
immutable HandlerTable scanu_default_handler = HandlerTable(&_scan_handlers[0], _scan_handlers.length);
immutable HandlerTable me_default_handler = HandlerTable(&_config_handlers[0], _config_handlers.length);
immutable HandlerTable sm_default_handler = HandlerTable(&_station_handlers[0], _station_handlers.length);
immutable HandlerTable apm_default_handler = HandlerTable(&_ap_handlers[0], _ap_handlers.length);
immutable HandlerTable bam_default_handler;
immutable HandlerTable cfg_default_handler;

void me_init()
{
    sm_env[] = 0;
    apm_env = ApTable.init;
    _ap = Ap.init;
}

void rxu_cntrl_init()
{
    co_list_init(&rxu_cntrl_env.upload);
}

// Received frames are passed on at once, so these two events have nothing to do.
void rxu_cntrl_evt(int)
{
    ke_evt_clear(event_receive);
}

void rxu_swdesc_upload_evt(int)
{
    ke_evt_clear(event_upload);
}

// Returning 0 has the library release the frame.
int rxu_cntrl_frame_handle(rx_descriptor* descriptor)
{
    rx_header* header = descriptor.header;
    rx_payload* payload = header.payload;
    if (!(header.status & rx_status_success) || !_ap.running || header.length < management_header || header.length > payload.last + 1 - payload.start)
        return 0;

    ubyte[] frame = payload.start[0 .. header.length];
    ubyte kind = frame[0] & 0x0C;
    if (kind == 0)
        receive_management(frame, header.rssi);
    else if (kind == 8)
        receive_data(frame, header.status);
    return 0;
}

bool txu_cntrl_push(TxDescriptor* frame, uint queue)
{
    VifInfo* vif = &vif_info_tab[frame.host.vif_idx];
    if (vif.type != vif_type_ap || !_ap.running || !txl_cntrl_tx_check(vif))
    {
        txl_cntrl_inc_pck_cnt();
        bool enabled = irq_disable();
        txl_cfm_push(frame, 0xC000_0000, queue);
        if (enabled)
            irq_enable();
        return false;
    }

    StaInfo* sta = &sta_info_tab[frame.host.staid];
    if (sta.tx_flags & tx_power_changed)
        update_tx_power(sta);
    frame.policy = sta.policy;
    frame.length = frame.host.packet_len;
    frame.llc_length = has_ethertype(frame) ? 8 : 0;
    frame.header_length = cast(ubyte)(management_header + frame.llc_length);
    frame.trailer_length = 0;
    return txl_cntrl_push(frame, queue);
}

// Writes the header backwards from where the payload starts.
void txu_cntrl_frame_build(TxDescriptor* frame, ubyte* end)
{
    if (has_ethertype(frame))
    {
        static immutable ubyte[6] snap = [0xAA, 0xAA, 0x03, 0, 0, 0];
        end -= 8;
        end[0 .. 6] = snap;
        *cast(ushort*)(end + 6) = frame.host.ethertype;
    }
    ubyte* header = end - management_header;
    header[0] = 0x08;
    header[1] = 0x02;
    header[4 .. 10] = frame.host.eth_dest_addr.array_;
    header[10 .. 16] = vif_info_tab[frame.host.vif_idx].mac;
    header[16 .. 22] = frame.host.eth_src_addr.array_;
    header[22 .. 24] = 0;
}

void txu_cntrl_cfm(TxDescriptor* frame)
{
    TxConfirm* confirm = frame.hardware.confirm;
    confirm.status |= 1;
    confirm.done = 0x101;
    txdesc_host* slot = cast(txdesc_host*)(cast(ubyte*)frame - txdesc_host.pad_txdesc.offsetof);
    slot.ready = 0;
    *cast(uint*)cast(size_t)frame.host.status_addr = confirm.status;
}

const(ubyte)* mac_ie_find(const(ubyte)* elements, ushort length, ubyte id)
{
    const(ubyte)* end = elements + length;
    while (end - elements >= 2 && end - elements >= 2 + elements[1])
    {
        if (elements[0] == id)
            return elements;
        elements += 2 + elements[1];
    }
    return null;
}

// Nothing is held back for a sleeping client yet.
bool apm_tx_int_ps_check(TxDescriptor*)
    => true;

void apm_tx_int_ps_postpone(TxDescriptor*, StaInfo*)
{
}

TxDescriptor* apm_tx_int_ps_get_postpone(VifInfo*, StaInfo*, int* stop)
{
    *stop = 0;
    return null;
}

void apm_tx_int_ps_clear(VifInfo*, ubyte)
{
}

void me_beacon_check(ubyte, ushort, uint)
{
}

void me_tx_cfm_singleton(TxDescriptor*)
{
}

void txu_cntrl_tkip_mic_append(TxDescriptor*, ubyte)
{
}

void sm_set_channel_coex_connected()
{
}

bool replay_counter_validate(void*, uint, uint)
    => true;

int cfg_api_element_general_get(void*, void*, void*)
    => 0;

int cfg_api_element_general_set(void*, void*, void*)
    => 0;

// The library's WPA interface, called from wifi_wpa.d. There is no encryption here yet.
int bl_wifi_register_wpa_cb_internal(const(wpa_funcs)* callbacks)
{
    wpa_cbs = callbacks;
    return 0;
}

bool bl_wifi_auth_done_internal(ubyte, ushort)
    => false;

int bl_wifi_set_appie_internal(ubyte, ubyte, ubyte*, ushort, bool)
    => -1;

bool bl_wifi_sta_is_ap_notify_completed_rsne_internal()
    => false;

int bl_wifi_set_sta_key_internal(ubyte, ubyte, int, int, int, const(ubyte)*, size_t, const(ubyte)*, size_t, bool)
    => -1;


extern(D):
private:

enum uint event_receive = 1 << 20;
enum uint event_upload = 1 << 29;
enum ubyte vif_type_ap = 2;
enum ubyte tx_power_changed = 1 << 4;
enum uint free_running_timer = 0x24B0_0120;
enum uint edca_registers = 0x24B0_0200;
enum size_t max_clients = NX_REMOTE_STA_MAX;
enum size_t frame_max = 256;

enum ubyte task_host = 9;

enum Mm : ushort
{
    sta_add = 10,
    set_beacon_interval = 16,
    beacon_interval_set = 17,
    set_basic_rates = 18,
    basic_rates_set = 19,
    set_bssid = 20,
    bssid_set = 21,
    set_vif_state = 24,
    set_idle = 26,
    idle_set = 27,
    change_beacon = 45,
    beacon_changed = 46,
}

enum : ushort
{
    scan_request = TASK_SCANU << 10,
    scan_confirm,
    scan_send_request = (TASK_SCANU << 10) + 5,
    scan_send_confirm,
    config_request = TASK_ME << 10,
    config_confirm,
    channel_config_request,
    channel_config_confirm,
    connect_request = TASK_SM << 10,
    connect_confirm,
    disconnect_request = (TASK_SM << 10) + 3,
    disconnect_confirm,
    abort_request = (TASK_SM << 10) + 7,
    abort_confirm,
    ap_start_request = TASK_APM << 10,
    ap_start_confirm,
    ap_stop_request,
    ap_stop_confirm,
    ap_client_added,
    ap_client_removed,
    ap_remove_client_request = (TASK_APM << 10) + 7,
    ap_remove_client_confirm,
    ap_max_clients_request,
    ap_max_clients_confirm,
}

alias Handler = extern(C) int function(ushort id, void* message, ubyte to, ubyte from) nothrow @nogc;

struct HandlerEntry
{
    uint id;
    Handler handler;
}

struct HandlerTable
{
    immutable(HandlerEntry)* entries;
    uint count;
}

struct ListHead
{
    void* first;
    void* last;
}

struct ReceiveEnv
{
    ubyte[64] unused;
    ListHead upload;
    ubyte[24] unused2;
}
static assert(ReceiveEnv.sizeof == 96);

// sta_table_get_sta_info finds the client for each frame sent in here.
struct ApTable
{
    struct Entry
    {
        ubyte[6] mac;
        uint unused;
        bool used;
        ubyte sta;
    }

    ubyte[89] unused;
    ubyte vif;
    ubyte group_sta;
    Entry[max_clients] clients;
    uint unused2;
}
static assert(ApTable.vif.offsetof == 89 && ApTable.clients.offsetof == 92 && ApTable.Entry.used.offsetof == 12 && ApTable.sizeof == 176);

struct VifInfo
{
    ubyte[8] unused;
    uint[4] edca;
    ubyte[40] unused2;
    void* channel;
    ubyte[12] unused3;
    ubyte[6] mac;
    ubyte type;
    ubyte index;
    bool active;
    ubyte[241] unused4;
    ubyte sleeping;
    ubyte[1157] unused5;
    uint flags;
    ubyte[12] unused6;
}
static assert(VifInfo.channel.offsetof == 64 && VifInfo.mac.offsetof == 80 && VifInfo.sleeping.offsetof == 330);
static assert(VifInfo.flags.offsetof == 1488 && VifInfo.sizeof == 1504);

struct StaInfo
{
    ubyte[4] unused;
    ubyte[6] mac;
    ubyte[26] unused2;
    ushort aid;
    ubyte[2] unused3;
    ubyte index;
    ubyte[279] unused4;
    TxPolicy* policy;
    ubyte[10] unused5;
    ubyte tx_flags;
    ubyte[33] unused6;
}
static assert(StaInfo.aid.offsetof == 36 && StaInfo.index.offsetof == 40 && StaInfo.policy.offsetof == 320);
static assert(StaInfo.tx_flags.offsetof == 334 && StaInfo.sizeof == 368);

struct TxPolicy
{
    uint[3] unused;
    uint key;
    uint retries;
    uint[4] rates;
    uint[4] power;
    uint control;
    uint control2;
}
static assert(TxPolicy.sizeof == 60);

struct TxConfirm
{
    uint[3] unused;
    ushort done;
    uint status;
}
static assert(TxConfirm.status.offsetof == 16);

struct TxHardware
{
    TxConfirm* confirm;
    uint[4] unused;
    uint start;
    uint end;
    uint length;
}

struct TxDescriptor
{
    void* next;
    hostdesc host;
    TxPolicy* policy;
    uint unused;
    ushort length;
    ubyte header_length;
    ubyte llc_length;
    ubyte trailer_length;
    ubyte[7] unused2;
    ubyte* buffer;
    TxHardware* hardware;
}
static assert(TxDescriptor.policy.offsetof == 84 && TxDescriptor.length.offsetof == 92 && TxDescriptor.buffer.offsetof == 104);

enum size_t tx_buffer_frame = 348;

struct TxControl
{
    ubyte[84] unused;
    ushort sequence;
    ubyte[2] unused2;
}

struct ChannelRequest
{
    ubyte band;
    ubyte width;
    ushort primary;
    ushort centre;
    ushort centre2;
    byte power;
}

struct ClientRequest
{
    uint partial_aid;
    ushort ampdu_length;
    ubyte[6] mac;
    ubyte ampdu_spacing;
    ubyte vif;
    byte rssi;
    uint[2] tsf;
    ubyte rate;
}
static assert(ClientRequest.vif.offsetof == 13 && ClientRequest.tsf.offsetof == 16);

struct StartRequest
{
    ubyte[14] basic_rates;
    ushort frequency;
    ubyte band;
    ubyte channel_flags;
    byte power;
    uint centre;
    uint centre2;
    ubyte width;
    bool hidden;
    uint beacon;
    ushort beacon_length;
    ushort tim_offset;
    ushort interval;
    uint flags;
    ushort port_ethertype;
    ubyte tim_length;
    ubyte vif;
    bool embedded;
    ubyte[13] rates;
    ubyte dtim_period;
    bool qos;
    ubyte ssid_length;
    char[33] ssid;
    bool secured;
    char[65] password;
    ubyte extra_length;
    ubyte[64] extra;
}
static assert(StartRequest.centre.offsetof == 20 && StartRequest.beacon.offsetof == 32 && StartRequest.flags.offsetof == 44);
static assert(StartRequest.vif.offsetof == 51 && StartRequest.ssid_length.offsetof == 68 && StartRequest.extra_length.offsetof == 168);

struct Client
{
    bool used;
    ushort sequence;
    uint heard;
}

struct Ap
{
    Client[max_clients] clients;    // by the library's station number
    bool starting;
    bool running;
    bool hidden;
    ubyte vif;
    ubyte channel;
    ubyte channel_index;
    ubyte dtim_period;
    ubyte limit = max_clients;
    ubyte ssid_length;
    ubyte extra_length;
    ushort interval;
    ushort last_sequence;
    ubyte[6] last_sender;
    char[32] ssid;
    ubyte[64] extra;
}

__gshared Ap _ap;

immutable HandlerEntry[2] _scan_handlers = [
    HandlerEntry(scan_request, &mac_refuse),
    HandlerEntry(scan_send_request, &mac_refuse),
];

immutable HandlerEntry[2] _config_handlers = [
    HandlerEntry(config_request, &mac_accept),
    HandlerEntry(channel_config_request, &mac_accept),
];

immutable HandlerEntry[3] _station_handlers = [
    HandlerEntry(connect_request, &mac_refuse),
    HandlerEntry(disconnect_request, &mac_accept),
    HandlerEntry(abort_request, &mac_accept),
];

immutable HandlerEntry[9] _ap_handlers = [
    HandlerEntry(ap_start_request, &mac_on_start),
    HandlerEntry(ap_stop_request, &mac_on_stop),
    HandlerEntry(ap_remove_client_request, &mac_on_remove_client),
    HandlerEntry(ap_max_clients_request, &mac_on_max_clients),
    HandlerEntry(Mm.bssid_set, &mac_on_step),
    HandlerEntry(Mm.basic_rates_set, &mac_on_step),
    HandlerEntry(Mm.beacon_interval_set, &mac_on_step),
    HandlerEntry(Mm.idle_set, &mac_on_step),
    HandlerEntry(Mm.beacon_changed, &mac_on_step),
];

extern(C)
{
    extern __gshared VifInfo[NX_VIRT_DEV_MAX] vif_info_tab;
    extern __gshared StaInfo[STA_TABLE_LEN] sta_info_tab;
    extern __gshared TxControl txl_cntrl_env;

    void co_list_init(ListHead* list);
    void ke_evt_clear(uint events);
    void* ke_msg_alloc(ushort id, ubyte to, ubyte from, ushort length);
    void ke_msg_send(const(void)* message);
    void ke_msg_send_basic(ushort id, ubyte to, ubyte from);
    ubyte chan_ctxt_add(const(ChannelRequest)* request, ubyte* index);
    void chan_ctxt_link(ubyte vif, ubyte index);
    void chan_ctxt_unlink(ubyte vif);
    ubyte mm_sta_add(const(ClientRequest)* request, ubyte* sta, ubyte* hardware_sta);
    void mm_sta_del(ubyte sta);
    void tpc_update_vif_tx_power(VifInfo* vif, byte* power, ubyte* index);
    uint tpc_get_vif_tx_power_vs_rate(uint rate);
    bool txl_cntrl_tx_check(VifInfo* vif);
    bool txl_cntrl_push(TxDescriptor* frame, uint queue);
    void txl_cntrl_inc_pck_cnt();
    void txl_cfm_push(TxDescriptor* frame, uint status, uint queue);
    TxDescriptor* txl_frame_get(uint length);
    bool txl_frame_push(TxDescriptor* frame, ubyte queue);
}

extern(C) int mac_accept(ushort id, void*, ubyte to, ubyte from)
{
    confirm_status(id, from, to, 0);
    return 0;
}

extern(C) int mac_refuse(ushort id, void*, ubyte to, ubyte from)
{
    confirm_status(id, from, to, 1);
    return 0;
}

T* new_message(T)(ushort id, size_t length = T.sizeof)
    => cast(T*)ke_msg_alloc(id, TASK_MM, TASK_APM, cast(ushort)length);

// The caller copies all of a confirmation into its own structure, so the size has to match.
void confirm_status(ushort request, ubyte to, ubyte from, ubyte status)
{
    ubyte* confirm = cast(ubyte*)ke_msg_alloc(cast(ushort)(request + 1), to, from, request == scan_send_request ? 4 : 1);
    *confirm = status;
    ke_msg_send(confirm);
}

bool has_ethertype(const(TxDescriptor)* frame) pure
{
    ushort type = frame.host.ethertype;
    return cast(ushort)(type << 8 | type >> 8) >= 0x600;
}

// Starting: each request to the library's MM task waits for the one before to be confirmed.
extern(C) int mac_on_start(ushort, void* param, ubyte, ubyte)
{
    auto request = cast(const(StartRequest)*)param;
    VifInfo* vif = &vif_info_tab[request.vif];
    ChannelRequest channel = ChannelRequest(request.band, request.width, request.frequency, cast(ushort)request.centre, cast(ushort)request.centre2, request.power);
    ubyte index;
    if (request.secured || _ap.starting || _ap.running || vif.type != vif_type_ap || request.ssid_length > 32 || request.extra_length > _ap.extra.length ||
        chan_ctxt_add(&channel, &index) != 0)
    {
        confirm_start(1, request.vif);
        return 0;
    }

    ubyte limit = _ap.limit;
    _ap = Ap.init;
    _ap.limit = limit;
    _ap.starting = true;
    _ap.vif = request.vif;
    _ap.hidden = request.hidden;
    _ap.channel = cast(ubyte)(request.frequency == 2484 ? 14 : (request.frequency - 2407) / 5);
    _ap.channel_index = index;
    _ap.dtim_period = request.dtim_period ? request.dtim_period : 1;
    _ap.interval = request.interval;
    _ap.ssid_length = request.ssid_length;
    _ap.ssid = request.ssid[0 .. 32];
    _ap.extra_length = request.extra_length;
    _ap.extra = request.extra;

    chan_ctxt_link(_ap.vif, index);
    foreach (i, ref value; vif.edca)
        value = (cast(const(uint)*)cast(size_t)edca_registers)[i];
    vif.flags = 0;
    vif.sleeping = 0;
    byte power = request.power;
    ubyte power_index;
    tpc_update_vif_tx_power(vif, &power, &power_index);

    auto message = new_message!(ubyte[7])(Mm.set_bssid);
    (*message)[0 .. 6] = vif.mac;
    (*message)[6] = _ap.vif;
    ke_msg_send(message);
    return 0;
}

extern(C) int mac_on_step(ushort id, void*, ubyte, ubyte)
{
    if (!_ap.starting)
        return 0;

    switch (id)
    {
        case Mm.bssid_set:
            static struct BasicRates
            {
                uint rates;
                ubyte vif;
                ubyte band;
                ubyte[2] unused;
            }
            auto message = new_message!BasicRates(Mm.set_basic_rates);
            *message = BasicRates(0x0F, _ap.vif);
            ke_msg_send(message);
            break;

        case Mm.basic_rates_set:
            auto message = new_message!(ushort[2])(Mm.set_beacon_interval);
            (*message)[0] = _ap.interval;
            (*message)[1] = _ap.vif;
            ke_msg_send(message);
            break;

        case Mm.beacon_interval_set:
            set_idle(false);
            break;

        case Mm.idle_set:
            send_beacon();
            break;

        default:
            finish_start();
            break;
    }
    return 0;
}

extern(C) int mac_on_stop(ushort, void*, ubyte to, ubyte from)
{
    if (_ap.running)
    {
        foreach (ubyte sta; 0 .. max_clients)
            remove_client(sta, 0);
        _ap.running = false;
        set_active(false);
        chan_ctxt_unlink(_ap.vif);
        set_idle(true);
    }
    ke_msg_send_basic(ap_stop_confirm, from, to);
    return 0;
}

extern(C) int mac_on_remove_client(ushort, void* param, ubyte to, ubyte from)
{
    auto request = cast(const(ubyte)*)param;
    ubyte sta = request[1];
    bool found = sta < max_clients && _ap.clients[sta].used;
    if (found)
    {
        send_leave(Subtype.deauth, sta_info_tab[sta].mac, 2);
        remove_client(sta, 2);
    }
    auto confirm = cast(apm_sta_del_cfm*)ke_msg_alloc(ap_remove_client_confirm, from, to, apm_sta_del_cfm.sizeof);
    *confirm = apm_sta_del_cfm(!found, request[0], sta);
    ke_msg_send(confirm);
    return 0;
}

extern(C) int mac_on_max_clients(ushort, void* param, ubyte to, ubyte from)
{
    ubyte wanted = *cast(const(ubyte)*)param;
    _ap.limit = wanted > max_clients ? max_clients : wanted;
    ke_msg_send_basic(ap_max_clients_confirm, from, to);
    return 0;
}

void finish_start()
{
    _ap.starting = false;
    VifInfo* vif = &vif_info_tab[_ap.vif];
    set_active(true);

    // Group frames go to a station entry of their own, whose address only has to look like a group address.
    ubyte group = cast(ubyte)(max_clients + _ap.vif);
    StaInfo* sta = &sta_info_tab[group];
    sta.mac = [1, 0, 0, 0, 0, 0];
    sta.index = group;
    sta.policy.rates = tx_rate(3, 1);
    sta.tx_flags = tx_power_changed;

    apm_env = ApTable.init;
    apm_env.vif = vif.index;
    apm_env.group_sta = group;
    _ap.running = true;
    confirm_start(0, _ap.vif);
}

void confirm_start(ubyte status, ubyte vif)
{
    auto confirm = cast(apm_start_cfm*)ke_msg_alloc(ap_start_confirm, task_host, TASK_APM, apm_start_cfm.sizeof);
    *confirm = apm_start_cfm(status, vif, _ap.channel_index, cast(ubyte)(max_clients + vif));
    ke_msg_send(confirm);
}

void set_active(bool active)
{
    auto message = new_message!(ubyte[4])(Mm.set_vif_state);
    (*message)[2] = active;
    (*message)[3] = _ap.vif;
    ke_msg_send(message);
}

void set_idle(bool idle)
{
    auto message = new_message!ubyte(Mm.set_idle);
    *message = idle;
    ke_msg_send(message);
}

size_t build_network(ubyte[] frame, bool beacon, out size_t tim)
{
    const(char)[] ssid = beacon && _ap.hidden ? null : _ap.ssid[0 .. _ap.ssid_length];
    size_t length = build_beacon_head(frame, vif_info_tab[_ap.vif].mac, ssid, _ap.channel, false);
    frame[32] = cast(ubyte)_ap.interval;
    frame[33] = cast(ubyte)(_ap.interval >> 8);
    tim = length;
    if (beacon)
    {
        // The library sends its own copy of this element and only takes the DTIM period from ours.
        ubyte[6] element = [5, 4, 0, _ap.dtim_period, 0, 0];
        frame[length .. length + 6] = element;
        length += 6;
    }
    length += build_beacon_tail(frame[length .. $], false);
    frame[length .. length + _ap.extra_length] = _ap.extra[0 .. _ap.extra_length];
    return length + _ap.extra_length;
}

void send_beacon()
{
    static struct Beacon
    {
        uint unused;
        ushort length;
        ushort tim;
        ubyte tim_length;
        ubyte vif;
        ubyte[2] unused2;
    }
    ubyte[frame_max] frame = void;
    size_t tim;
    size_t length = build_network(frame[], true, tim);
    auto message = new_message!Beacon(Mm.change_beacon, Beacon.sizeof + length);
    *message = Beacon(0, cast(ushort)length, cast(ushort)tim, 6, _ap.vif);
    (cast(ubyte*)(message + 1))[0 .. length] = frame[0 .. length];
    ke_msg_send(message);
}

void receive_management(scope const(ubyte)[] frame, byte rssi)
{
    immutable ubyte[6] mac = vif_info_tab[_ap.vif].mac;
    ubyte subtype = frame[0];
    if (subtype == Subtype.probe_request)
    {
        if (matches_ap_probe(frame, _ap.ssid[0 .. _ap.ssid_length], _ap.hidden))
            send_probe_response(frame[10 .. 16]);
        return;
    }
    if (frame[4 .. 10] != mac[] || frame[1] & 0x40)
        return;

    ubyte[6] sender = frame[10 .. 16];
    ushort sequence = cast(ushort)(frame[22] | frame[23] << 8);
    if (frame[1] & 0x08 && sequence == _ap.last_sequence && sender == _ap.last_sender)
        return;
    _ap.last_sequence = sequence;
    _ap.last_sender = sender;

    switch (subtype)
    {
        case Subtype.auth:
            if (frame.length < management_header + 6 || frame[26] != 1 || frame[27])
                return;
            ubyte[frame_max] reply = void;
            bool open = !frame[24] && !frame[25];
            send_management(reply[0 .. build_auth(reply[], sender, mac, mac, 2, open ? 0 : 13)]);
            break;

        case Subtype.assoc_request:
        case Subtype.reassoc_request:
            associate(frame, sender, rssi);
            break;

        case Subtype.deauth:
        case Subtype.disassoc:
            remove_client(find_client(sender), subtype == Subtype.deauth ? 2 : 3);
            break;

        default:
            break;
    }
}

void associate(scope const(ubyte)[] frame, ref const ubyte[6] mac, byte rssi)
{
    AssocRequest request;
    if (!parse_assoc_request(frame, request) || request.ssid != cast(const(ubyte)[])_ap.ssid[0 .. _ap.ssid_length])
        return;

    remove_client(find_client(mac), 5);
    ubyte sta = request.rsn ? no_client : add_client(mac, rssi, request.rates[0 .. request.rate_count]);
    ubyte[6] own = vif_info_tab[_ap.vif].mac;
    ubyte[frame_max] reply = void;
    ushort status = request.rsn ? 1 : sta == no_client ? 17 : 0;
    send_management(reply[0 .. build_assoc_response(reply[], frame[0] == Subtype.reassoc_request, mac, own, false, false, status, cast(ushort)(sta + 1))]);
    if (status)
        return;

    auto added = cast(apm_sta_add_ind_body*)ke_msg_alloc(ap_client_added, task_host, TASK_APM, apm_sta_add_ind_body.sizeof);
    added.sta_addr = mac;
    added.vif_idx = _ap.vif;
    added.sta_idx = sta;
    added.rssi = rssi;
    ke_msg_send(added);
}

enum ubyte no_client = 0xFF;

ubyte find_client(ref const ubyte[6] mac)
{
    foreach (ubyte sta; 0 .. max_clients)
        if (_ap.clients[sta].used && sta_info_tab[sta].mac == mac)
            return sta;
    return no_client;
}

ubyte add_client(ref const ubyte[6] mac, byte rssi, scope const(ubyte)[] rates)
{
    enum uint silent_us = 60_000_000;

    ubyte count, oldest = no_client;
    uint now = time_us(), longest = silent_us;
    foreach (ubyte sta; 0 .. max_clients)
    {
        if (!_ap.clients[sta].used)
            continue;
        ++count;
        uint silent = now - _ap.clients[sta].heard;
        if (silent >= longest)
        {
            longest = silent;
            oldest = sta;
        }
    }
    if (count >= _ap.limit)
    {
        if (oldest == no_client)
            return no_client;
        remove_client(oldest, 4);
    }

    ClientRequest request;
    request.mac = mac;
    request.vif = _ap.vif;
    request.rssi = rssi;
    ubyte sta, hardware_sta;
    if (mm_sta_add(&request, &sta, &hardware_sta) != 0)
        return no_client;
    _ap.clients[sta] = Client(true, 0xFFFF, now);

    StaInfo* info = &sta_info_tab[sta];
    info.aid = cast(ushort)(sta + 1);
    info.policy.key = (sta + 8) << 10;
    info.policy.control = 0x2200;
    set_rates(info.policy.rates, rates);
    info.tx_flags = tx_power_changed;

    foreach (ref entry; apm_env.clients)
        if (!entry.used)
        {
            entry = ApTable.Entry(mac, 0, true, sta);
            break;
        }
    return sta;
}

void remove_client(ubyte sta, ushort reason)
{
    if (sta >= max_clients || !_ap.clients[sta].used)
        return;
    _ap.clients[sta].used = false;
    foreach (ref entry; apm_env.clients)
        if (entry.used && entry.sta == sta)
            entry = ApTable.Entry.init;
    mm_sta_del(sta);

    auto removed = cast(apm_sta_del_ind_body*)ke_msg_alloc(ap_client_removed, task_host, TASK_APM, apm_sta_del_ind_body.sizeof);
    *removed = apm_sta_del_ind_body(0, reason, sta);
    ke_msg_send(removed);
}

// The radio works down these four as tries fail. Nothing adapts them yet, so they start well below the top rate.
void set_rates(ref uint[4] chosen, scope const(ubyte)[] supported)
{
    static immutable ubyte[6] order = [48, 22, 11, 4, 2, 12];
    static immutable ubyte[6] index = [8, 3, 2, 1, 0, 4];
    size_t count;
    foreach (i, rate; order)
        foreach (offered; supported)
            if (offered == rate && count < chosen.length)
            {
                chosen[count++] = tx_rate(index[i], 2);
                break;
            }
    foreach (ref rate; chosen[count .. $])
        rate = count ? chosen[count - 1] : tx_rate(0, 2);
}

// Rates 0 to 3 are 1, 2, 5.5 and 11 Mb/s, sent with the long preamble every receiver takes. 4 to 11 are 6 to 54 Mb/s.
uint tx_rate(uint index, uint tries) pure
    => tries << 29 | (index < 4 ? 0x400 : 0) | index;

void update_tx_power(StaInfo* sta)
{
    foreach (i, rate; sta.policy.rates)
        sta.policy.power[i] = tpc_get_vif_tx_power_vs_rate(rate);
    sta.tx_flags &= cast(ubyte)~tx_power_changed;
}

void receive_data(ubyte[] frame, uint status)
{
    enum ubyte to_ap = 0x01, from_ap = 0x02, more_fragments = 0x04, retry = 0x08, encrypted = 0x40, ordered = 0x80;

    if ((frame[1] & (to_ap | from_ap)) != to_ap || frame[4 .. 10] != vif_info_tab[_ap.vif].mac[])
        return;
    uint sta = (status >> 15 & 0x3FF) - 8;
    if (!(status & rx_status_known_sender) || sta >= max_clients || !_ap.clients[sta].used)
    {
        ubyte[6] sender = frame[10 .. 16];
        send_leave(Subtype.deauth, sender, 7);
        return;
    }

    Client* client = &_ap.clients[sta];
    client.heard = time_us();
    bool qos = (frame[0] & 0x80) != 0;
    size_t header = management_header + (qos ? 2 : 0) + (qos && frame[1] & ordered ? 4 : 0);
    bool empty = (frame[0] & 0x40) != 0;
    if (empty || frame[1] & (encrypted | more_fragments) || frame[22] & 0x0F || frame.length < header + 8 || (qos && frame[24] & 0x80))
        return;
    ushort sequence = cast(ushort)(frame[22] | frame[23] << 8);
    if (frame[1] & retry && sequence == client.sequence)
        return;
    client.sequence = sequence;

    ubyte[12] addresses = void;
    addresses[0 .. 6] = frame[16 .. 22];
    addresses[6 .. 12] = frame[10 .. 16];
    static immutable ubyte[6] snap = [0xAA, 0xAA, 0x03, 0, 0, 0], tunnel = [0xAA, 0xAA, 0x03, 0, 0, 0xF8];
    const llc = frame[header .. header + 6];
    size_t start;
    if (llc == snap || llc == tunnel)
        start = header - 6;
    else
    {
        size_t length = frame.length - header;
        start = header - 14;
        frame[header - 2] = cast(ubyte)(length >> 8);
        frame[header - 1] = cast(ubyte)length;
    }
    frame[start .. start + 12] = addresses;
    receive_frame(_ap.vif, frame[start .. $]);
}

void send_probe_response(scope const(ubyte)[] to)
{
    ubyte[frame_max] frame = void;
    size_t tim;
    size_t length = build_network(frame[], false, tim);
    frame[0] = Subtype.probe_response;
    frame[4 .. 10] = to;
    send_management(frame[0 .. length]);
}

void send_leave(Subtype subtype, ref const ubyte[6] to, ushort reason)
{
    ubyte[6] mac = vif_info_tab[_ap.vif].mac;
    ubyte[management_header + 2] frame = void;
    send_management(frame[0 .. build_leave(frame[], subtype, to, mac, mac, reason)]);
}

// The library has only a few of these buffers. The other side asks again if one is refused.
void send_management(scope const(ubyte)[] data)
{
    TxDescriptor* frame = txl_frame_get(frame_max);
    if (!frame)
        return;
    ubyte* to = frame.buffer + tx_buffer_frame;
    to[0 .. data.length] = data;
    uint sequence = ++txl_cntrl_env.sequence << 4;
    to[22] = cast(ubyte)sequence;
    to[23] = cast(ubyte)(sequence >> 8);
    frame.hardware.end = frame.hardware.start + cast(uint)data.length - 1;
    frame.hardware.length = cast(uint)data.length + 4;
    frame.header_length = 0;
    frame.trailer_length = 0;
    frame.host.vif_idx = _ap.vif;
    frame.host.staid = 0xFF;
    txl_frame_push(frame, 3);
}

uint time_us()
    => *cast(const(uint)*)cast(size_t)free_running_timer;
