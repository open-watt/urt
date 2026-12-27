#include "include.h"
#include "apm_task.h"
#include "co_status.h"
#include "hal_desc.h"
#include "ke_msg.h"
#include "mac_frame.h"
#include "me_task.h"
#include "phy.h"
#include "rw_pub.h"
#include "rw_ieee80211.h"
#include "sta_mgmt.h"
#include "str_pub.h"
#if defined(BEKEN_NATIVE)
#include "mem_pub.h"
#endif
#include "txl_frame.h"

enum { no_station = 0xff, pending_station = 0xfe };
enum { request_timeout = 2, station_timeout = 300 };
enum { max_poll_misses = 2 };
// Keep these values in sync with ApRejectReason in wifi.d.
enum { ap_full, ap_add_pending, ap_sdk_rejected };
extern void urt_rw_ap_warn(unsigned reason, unsigned detail);
extern uint32_t urt_rw_ap_seconds(void);
extern void urt_rw_ap_client(const uint8_t *mac, bool joined);
struct ap_station
{
    uint8_t mac[6];
    uint8_t index;
    uint8_t response;
    bool removing;
    bool joined;
#if defined(BEKEN_NATIVE)
    bool rejoin;
    uint16_t sequence;
#endif
    uint8_t poll_misses;
    uint32_t since;
    uintptr_t probe;
};
static struct ap_station stations[NX_REMOTE_STA_MAX];
static struct ap_station *pending;
static uint8_t station_limit;
static uint8_t ap_mac[6];
#if defined(BEKEN_NATIVE)
static bool secured;
static bool deletion_failed;
extern void urt_ap_join(uint8_t vif, uint8_t slot, uint8_t index, const uint8_t *mac);
extern void urt_ap_leave(uint8_t slot);
extern bool urt_ap_handshaking(uint8_t slot);
extern bool urt_ap_accept(const uint8_t *ies, uint16_t length);
#endif
static uintptr_t probe_serial;
static const uint8_t ap_rates[] = { 130, 132, 139, 150, 12, 18, 24, 36, 48, 72, 96, 108 };

/* Asynchronous MAC requests for the existing uRT KE service loop. The caller
 * retains the beacon until the interface is stopped or the MAC is quiesced. */
int urt_rw_ap_add_interface(const uint8_t mac[6])
{
    return rw_msg_send_add_if(mac, NL80211_IFTYPE_AP, 0, NULL);
}

uint8_t urt_rw_ap_peer_capacity(void)
{
    return NX_REMOTE_STA_MAX;
}

int urt_rw_ap_start(uint8_t vif, uint8_t channel, uint8_t *beacon, uint16_t size, uint16_t tim_offset, uint8_t max_clients)
{
    if (vif >= NX_VIRT_DEV_MAX || channel == 0 || channel > 13 || !beacon || tim_offset < 24 || tim_offset > size ||
        size - tim_offset < 6 || max_clients > NX_REMOTE_STA_MAX)
        return -1;

#if defined(BEKEN_NATIVE)
    if (tim_offset < 36)
        return -1;
#endif

    struct apm_start_req *req = ke_msg_alloc(APM_START_REQ, TASK_APM, TASK_API, sizeof(*req));
    if (!req)
        return -1;

    os_memset(req, 0, sizeof(*req));
    req->basic_rates.length = 4;
    os_memcpy(req->basic_rates.array, ap_rates, 4);
    req->chan.band = PHY_BAND_2G4;
    req->chan.freq = rw_ieee80211_get_centre_frequency(channel);
    req->center_freq1 = req->chan.freq;
    req->bcn_addr = (uint32_t)beacon;
    req->bcn_len = size;
    req->tim_oft = tim_offset;
    req->tim_len = 6;
    req->bcn_int = 100;
    req->ctrl_port_ethertype = 0x8e88;
    req->vif_idx = vif;
#if defined(BEKEN_NATIVE)
    deletion_failed = false;
    secured = (beacon[34] & 0x10) != 0;
    if (secured)
        req->flags = WPA_WPA2_IN_USE | CONTROL_PORT_HOST;
#endif
    station_limit = max_clients;
    pending = NULL;
    for (uint8_t i = 0; i < station_limit; ++i)
    {
        stations[i].index = no_station;
        stations[i].joined = false;
    }
    os_memcpy(ap_mac, beacon + 10, sizeof(ap_mac));
    ke_msg_send(req);
    return 0;
}

static int queue_management(uint8_t vif, uint8_t *frame, uint16_t length)
{
    struct me_mgmt_tx_req *req = ke_msg_alloc(ME_MGMT_TX_REQ, TASK_ME, TASK_API, sizeof(*req));
    if (!req)
    {
        os_free(frame);
        return -1;
    }

    os_memset(req, 0, sizeof(*req));
    req->addr = (uint32_t)frame;
    req->hostid = req->addr;
    req->len = length;
    req->vif_idx = vif;
    req->req_malloc_flag = 1;
    ke_msg_send(req);
    return 0;
}

int urt_rw_ap_probe_reply(uint8_t vif, const uint8_t *beacon, uint16_t size, uint16_t tim_offset, const uint8_t *station, const char *hidden_ssid, uint8_t hidden_length)
{
    enum { tim_size = 6, ssid_offset = 38 };
    uint16_t length = size - tim_size + hidden_length;
    uint8_t *frame = os_malloc(length);
    if (!frame)
        return -1;

    os_memcpy(frame, beacon, ssid_offset);
    if (hidden_length)
    {
        frame[ssid_offset - 1] = hidden_length;
        os_memcpy(frame + ssid_offset, hidden_ssid, hidden_length);
    }
    os_memcpy(frame + ssid_offset + hidden_length, beacon + ssid_offset, tim_offset - ssid_offset);
    os_memcpy(frame + tim_offset + hidden_length, beacon + tim_offset + tim_size, size - tim_offset - tim_size);
    frame[0] = 0x50;
    os_memcpy(frame + 4, station, 6);
    return queue_management(vif, frame, length);
}

static int reply(uint8_t vif, uint8_t subtype, const uint8_t *station, uint8_t status, uint16_t aid)
{
    const bool auth = subtype == 0xb0;
    const bool leaving = subtype == 0xa0 || subtype == 0xc0;
    uint16_t length = leaving ? 26 : 30 + (auth ? 0 : sizeof(ap_rates) + 4);
    uint8_t *frame = os_malloc(length);
    if (!frame)
        return -1;

    os_memset(frame, 0, length);
    frame[0] = subtype;
    os_memcpy(frame + 4, station, 6);
    os_memcpy(frame + 10, ap_mac, 6);
    os_memcpy(frame + 16, ap_mac, 6);
    if (leaving)
        frame[24] = status;
    else if (auth)
    {
        frame[26] = 2;
        frame[28] = status;
    }
    else
    {
        frame[24] = 0x21;
#if defined(BEKEN_NATIVE)
        if (secured)
            frame[24] |= 0x10;
#endif
        frame[26] = status;
        if (!status)
        {
            frame[28] = aid & 0xff;
            frame[29] = 0xc0 | (aid >> 8);
        }
        frame[30] = 1;
        frame[31] = 8;
        os_memcpy(frame + 32, ap_rates, 8);
        frame[40] = 50;
        frame[41] = sizeof(ap_rates) - 8;
        os_memcpy(frame + 42, ap_rates + 8, sizeof(ap_rates) - 8);
    }
    return queue_management(vif, frame, length);
}

int urt_rw_ap_start_status(const struct ke_msg *message, uint8_t *vif)
{
    if (message->id != APM_START_CFM)
        return -1;
    const struct apm_start_cfm *confirmation = (const struct apm_start_cfm *)message->param;
    *vif = confirmation->vif_idx;
#if defined(BEKEN_NATIVE)
    if (confirmation->status == CO_OK)
    {
        // This MAC discards every management frame until the host reports that it is ready.
        struct apm_start_done_ind *done = ke_msg_alloc(APM_START_DONE_IND, TASK_APM, TASK_API, sizeof(*done));
        if (!done)
            return CO_FAIL;
        done->started = true;
        ke_msg_send(done);
    }
#endif
    // Clients from before a restart still think they are connected.
    static const uint8_t everyone[6] = { 0xff, 0xff, 0xff, 0xff, 0xff, 0xff };
    if (confirmation->status == CO_OK)
        reply(*vif, 0xc0, everyone, MAC_RS_PREVIOUS_AUTH_NOT_VALID, 0);
    return confirmation->status;
}

static struct ap_station *find_station(const uint8_t *mac)
{
    for (uint8_t i = 0; i < station_limit; ++i)
        if (stations[i].index != no_station && !os_memcmp(stations[i].mac, mac, sizeof(stations[i].mac)))
            return &stations[i];
    return NULL;
}

static uint16_t station_aid(const struct ap_station *station)
{
    return (uint16_t)(station - stations) + 1;
}

static void remove_station(struct ap_station *slot, uint32_t now)
{
    if (slot->removing)
        return;
#if defined(BEKEN_NATIVE)
    if (secured)
        urt_ap_leave(slot - stations);
#endif
    if (rw_msg_send_me_sta_del(slot->index, false))
    {
#if defined(BEKEN_NATIVE)
        if (secured)
            deletion_failed = true;
#endif
        return;
    }
    slot->removing = true;
    slot->since = now;
}

void urt_rw_ap_joined(uint8_t slot)
{
    stations[slot].joined = true;
    urt_rw_ap_client(stations[slot].mac, true);
}

#if defined(BEKEN_NATIVE)
void urt_rw_ap_drop(uint8_t vif, uint8_t slot)
{
    struct ap_station *station = &stations[slot];
    if (station->index >= pending_station || station->removing)
        return;
    reply(vif, 0xa0, station->mac, MAC_RS_4WAY_HANDSHAKE_TIMEOUT, 0);
    remove_station(station, urt_rw_ap_seconds());
}

bool urt_rw_ap_serves(const uint8_t *mac)
{
    struct ap_station *slot = find_station(mac);
    return slot && slot->index < pending_station && !slot->removing;
}
#endif

void urt_rw_ap_note_rx(const uint8_t *station)
{
    struct ap_station *slot = find_station(station);
    if (slot && slot->index < pending_station && !slot->removing)
    {
        slot->since = urt_rw_ap_seconds();
        slot->poll_misses = 0;
        slot->probe = 0;
    }
}

static void confirm_probe(void *context, uint32_t status)
{
    for (uint8_t i = 0; i < station_limit; ++i)
    {
        struct ap_station *slot = &stations[i];
        if (slot->probe != (uintptr_t)context || slot->index >= pending_station || slot->removing)
            continue;

        slot->probe = 0;
        if (status & FRAME_SUCCESSFUL_TX_BIT)
        {
            slot->since = urt_rw_ap_seconds();
            slot->poll_misses = 0;
        }
        else if (status & RETRY_LIMIT_REACHED_BIT)
            ++slot->poll_misses;
        return;
    }
}

static int add_station(uint8_t vif, struct ap_station *slot, uint8_t response)
{
    struct me_sta_add_req *req = ke_msg_alloc(ME_STA_ADD_REQ, TASK_ME, TASK_API, sizeof(*req));
    if (!req)
        return -1;

    os_memset(req, 0, sizeof(*req));
    os_memcpy(req->mac_addr.array, slot->mac, sizeof(slot->mac));
    req->vif_idx = vif;
    req->aid = station_aid(slot);
    req->rate_set.length = sizeof(ap_rates);
    os_memcpy(req->rate_set.array, ap_rates, sizeof(ap_rates));
    slot->index = pending_station;
    slot->removing = false;
    slot->poll_misses = 0;
    slot->probe = 0;
    slot->since = urt_rw_ap_seconds();
    slot->response = response;
    pending = slot;
    ke_msg_send(req);
    return 0;
}

#if defined(BEKEN_NATIVE)
bool urt_rw_ap_rejoining(void)
{
    if (secured)
        for (uint8_t i = 0; i < station_limit; ++i)
            if (stations[i].index < pending_station && stations[i].rejoin)
                return true;
    return false;
}
#endif

int urt_rw_ap_poll(uint8_t vif)
{
    uint32_t now = urt_rw_ap_seconds();
#if defined(BEKEN_NATIVE)
    if (deletion_failed)
        return -1;
#endif
    // The add confirmation carries no request ID. Only a MAC reset can
    // discard a timed-out request without accepting a stale confirmation.
    if (pending && now - pending->since >= request_timeout)
        return -1;

    bool active = pending != NULL;
    for (uint8_t i = 0; i < station_limit; ++i)
    {
        struct ap_station *slot = &stations[i];
        if (slot->index >= pending_station)
            continue;

        const struct sta_info_tag *entry = sta_mgmt_get_sta(slot->mac);
        if (!entry || !entry->valid || entry->staid != slot->index || entry->inst_nbr != vif)
        {
#if defined(BEKEN_NATIVE)
            if (secured)
                urt_ap_leave(i);
            if (secured && slot->rejoin && pending)
                continue;
#endif
            slot->index = no_station;
            if (slot->joined)
                urt_rw_ap_client(slot->mac, false);
            slot->joined = false;
#if defined(BEKEN_NATIVE)
            // Wait for the firmware to release the old station and keys.
            if (secured && slot->rejoin)
            {
                slot->rejoin = false;
                if (add_station(vif, slot, slot->response))
                    return -1;
                active = true;
            }
#endif
        }
        else
        {
            if (slot->removing)
            {
                if (now - slot->since >= request_timeout)
                    return -1;
            }
            else if (now - slot->since >= station_timeout)
            {
                if (slot->poll_misses >= max_poll_misses)
                {
                    reply(vif, 0xa0, slot->mac, MAC_RS_DIASSOC_INACTIVITY, 0);
                    remove_station(slot, now);
                }
                else if (!slot->probe)
                {
                    // Vendor hostapd also polls quiet peers with an acknowledged null frame.
                    if (++probe_serial == 0)
                        ++probe_serial;
                    slot->probe = probe_serial;
#if defined(BEKEN_NATIVE)
                    if (txl_frame_send_null_frame(slot->index, confirm_probe, (void *)slot->probe, 0) != CO_OK)
#else
                    if (txl_frame_send_null_frame(slot->index, confirm_probe, (void *)slot->probe) != CO_OK)
#endif
                        slot->probe = 0;
                }
            }
            active = true;
        }
    }
    return active;
}

int urt_rw_ap_manage(uint8_t vif, const uint8_t *frame, uint16_t length)
{
    if (length < 24 || os_memcmp(frame + 4, ap_mac, 6) || os_memcmp(frame + 16, ap_mac, 6))
        return 0;

    const uint8_t *station = frame + 10;
    switch (frame[0] & 0xfc)
    {
    case 0xb0:
        if (length < 30 || frame[24] || frame[25] || frame[26] != 1 || frame[27])
            return 0;
        return reply(vif, 0xb0, station, 0, 0);
    case 0x00:
    case 0x20:
    {
        if (length < ((frame[0] & 0x20) ? 34 : 28))
            return 0;
        uint8_t response = (frame[0] & 0x20) | 0x10;
#if defined(BEKEN_NATIVE)
        uint16_t sequence = frame[22] | (frame[23] << 8);
        uint16_t offset = (frame[0] & 0x20) ? 34 : 28;
        if (secured && !urt_ap_accept(frame + offset, length - offset))
            return reply(vif, response, station, 40, 0);
#endif
        struct ap_station *slot = find_station(station);
        if (slot)
        {
            if (slot->index == pending_station || slot->removing)
                return 0;
#if defined(BEKEN_NATIVE)
            // Only a retry of the current handshake may reuse its station and
            // association response.
            if (secured && !((frame[1] & 8) && sequence == slot->sequence &&
                response == slot->response && urt_ap_handshaking(slot - stations)))
            {
                remove_station(slot, urt_rw_ap_seconds());
                if (!slot->removing)
                    return -1;
                slot->rejoin = true;
                slot->sequence = sequence;
                slot->response = response;
                return 0;
            }
#endif
            return reply(vif, response, station, 0, station_aid(slot));
        }

        // ME_STA_ADD_CFM has no request identity, so only one add can be outstanding.
        if (pending)
        {
            urt_rw_ap_warn(ap_add_pending, 0);
            return reply(vif, response, station, 17, 0);
        }
        for (uint8_t i = 0; i < station_limit; ++i)
            if (stations[i].index == no_station)
            {
                slot = &stations[i];
                break;
            }
        if (!slot)
        {
            urt_rw_ap_warn(ap_full, station_limit);
            return reply(vif, response, station, 17, 0);
        }

        os_memcpy(slot->mac, station, sizeof(slot->mac));
#if defined(BEKEN_NATIVE)
        slot->sequence = sequence;
        slot->rejoin = false;
#endif
        return add_station(vif, slot, response);
    }
    case 0xa0:
    case 0xc0:
    {
        struct ap_station *slot = length >= 26 ? find_station(station) : NULL;
        if (slot && slot->index < pending_station)
        {
#if defined(BEKEN_NATIVE)
            slot->rejoin = false;
#endif
            remove_station(slot, urt_rw_ap_seconds());
        }
        return 0;
    }
    default:
        return 0;
    }
}

bool urt_rw_ap_station_message(uint8_t vif, const struct ke_msg *message)
{
    if (message->id != ME_STA_ADD_CFM || !pending)
        return false;

    const struct me_sta_add_cfm *confirmation = (const void *)message->param;
    struct ap_station *slot = pending;
    pending = NULL;
    slot->index = confirmation->status == 0 ? confirmation->sta_idx : no_station;
    if (slot->index != no_station)
    {
        slot->since = urt_rw_ap_seconds();
#if defined(BEKEN_NATIVE)
        if (!secured)
#endif
        {
            rw_msg_me_set_control_port_req(true, slot->index);
            urt_rw_ap_joined(slot - stations);
        }
    }
    else
        urt_rw_ap_warn(ap_sdk_rejected, confirmation->status);
    int result = reply(vif, slot->response, slot->mac, slot->index == no_station ? 17 : 0, station_aid(slot));
#if defined(BEKEN_NATIVE)
    if (secured && slot->index != no_station)
    {
        if (result)
            remove_station(slot, urt_rw_ap_seconds());
        else
            urt_ap_join(vif, slot - stations, slot->index, slot->mac);
    }
#else
    (void)result;
#endif
    return true;
}
