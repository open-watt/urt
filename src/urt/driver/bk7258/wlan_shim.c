/* The requests to Beken's Wi-Fi MAC, which need the vendor's own headers. Built only with BK7258_WLAN=1.
 *
 * Each request waits for the MAC's confirmation, so its caller must be a vendor task, except where noted. Results are 0
 * for success. The callbacks are in wlan_link.d, whose Network matches struct network here. */
#include <common/bk_include.h>
#include <driver/int_types.h>
#include <modules/pm.h>
#include <os/os.h>
#include "bk_phy_adapter.h"
#include "bk_rf_adapter.h"
#include "bk_rf_internal.h"
#include "bk_rw.h"
#include "bk_wifi_adapter.h"
#include "bk_wifi_types.h"
#include "generated/lmac_msg.h"
#include "generated/lmac_wifi_adapter.h"
#include "reg_access.h"
#include "rwnx_defs.h"
#include "rwnx_intf.h"
#include "rwnx_rx.h"
#include "rw_msg_rx.h"
#include "rwnx_tx.h"
#include "rw_msdu.h"
#include "skbuff.h"
#include "wpa_ctrl.h"
#include "lwip/pbuf.h"

wifi_os_funcs_t *g_wifi_funcs;
wifi_os_variable_t *g_wifi_vars;

struct network
{
    const uint8_t *bssid, *elements;
    uint16_t length, capabilities;
    int16_t rssi;
    uint8_t channel;
};

struct management
{
    uint16_t length;
    uint8_t vif;
    uint8_t frame[];
};

struct payload;

extern void bk7258_wlan_captured(const struct payload *payload, uint32_t length, int8_t rssi, uint8_t channel);
extern void bk7258_wlan_scanned(void);
extern void bk7258_wlan_joined(uint32_t status, const uint8_t *bssid, uint32_t peer);
extern void bk7258_wlan_left(uint32_t reason);
extern void bk7258_wlan_probed(uint32_t peer, uint32_t present);

extern int calibration_init(void);
extern void rwnxl_init(void);
extern void vnd_cal_overlay(void);
extern void bk_phy_adapter_init(void);
extern void bk_rf_adapter_init(void);
extern int bmsg_tx_sender_ext(struct pbuf *p, uint32_t vif, void *cb, void *param);
extern void urt_four_address_heard(uint8_t peer, bool encrypted);
extern bool urt_ignores_broadcast(uint8_t peer, const uint8_t *source);
extern void bmsg_skt_tx_sender(void *request);

/* The order is the vendor's: the MAC before calibration, which it takes part in. */
int bk7258_wlan_init(void)
{
    bk_phy_adapter_init();
    bk_rf_adapter_init();
    vnd_cal_overlay();
    g_wifi_funcs = &g_wifi_os_funcs;
    g_wifi_vars = &g_wifi_os_variable;
    bk_wifi_interrupt_init();
    bk_pm_module_vote_power_ctrl(PM_POWER_MODULE_NAME_WIFIP_MAC, PM_POWER_MODULE_STATE_ON);
    bk_pm_module_vote_power_ctrl(PM_POWER_MODULE_NAME_PHY, PM_POWER_MODULE_STATE_ON);
    bk_pm_module_vote_power_ctrl(PM_POWER_SUB_MODULE_NAME_PHY_WIFI, PM_POWER_MODULE_STATE_ON);
#ifdef CONFIG_SOC_BK7239XX
    bk_pm_clock_ctrl(PM_CLK_ID_RF, PM_CLK_CTRL_PWR_UP);
#endif
    bk_pm_clock_ctrl(PM_CLK_ID_MAC, PM_CLK_CTRL_PWR_UP);
    bk_pm_clock_ctrl(PM_CLK_ID_PHY, PM_CLK_CTRL_PWR_UP);
    rf_module_vote_ctrl(RF_OPEN, RF_BY_WIFI_BIT);
    rwnxl_init();
    int result = calibration_init();
    if (result == BK_OK)
        result = rwnx_intf_init();
    if (result == BK_OK)
        fhost_rxbuf_push();
    /* The message thread empties its lists when it first runs, which must come before the first request. */
    rtos_delay_milliseconds(1);
    if (result == BK_OK)
        result = rw_msg_send_reset();
    if (result == BK_OK)
        result = rw_msg_send_version_req();
    if (result == BK_OK)
        result = rwnx_handle_dynparams();
    if (result == BK_OK)
        result = rw_msg_send_me_config_req();
    if (result == BK_OK)
        result = rw_msg_send_me_chan_config_req();
    if (result == BK_OK)
        result = rw_msg_send_start();
    return result;
}

int bk7258_wlan_add(const uint8_t *mac, bool ap, uint8_t *vif)
{
    struct mm_add_if_cfm added = {.status = 1};
    int result = rw_msg_send_add_if(mac, ap ? NL80211_IFTYPE_AP : NL80211_IFTYPE_STATION, false, &added);
    *vif = added.inst_nbr;
    return result ? result : added.status;
}

int bk7258_wlan_remove(uint8_t vif)
{
    return rw_msg_send_remove_if(vif);
}

/* Ends with bk7258_wlan_scanned. */
int bk7258_wlan_scan(uint8_t vif, const char *name, uint8_t length, const uint8_t *channels, uint8_t count)
{
    /* A scan with no hits can otherwise leave the previous list visible. */
    SCAN_RST_UPLOAD_PTR previous = sr_get_scan_results();
    if (previous)
        sr_flush_scan_results(previous);
    struct scanu_start_req *req = ke_msg_alloc(SCANU_START_REQ, TASK_SCANU, TASK_API, sizeof *req);
    if (!req)
        return BK_ERR_NO_MEM;
    req->vif_idx = vif;
    req->ssid_cnt = 1;
    req->ssid[0].length = length;
    os_memcpy(req->ssid[0].array, name, length);
    os_memset(&req->bssid, 0xff, sizeof req->bssid);
    req->chan_cnt = count;
    for (unsigned i = 0; i < count; ++i)
    {
        const uint8_t channel = channels[i];
        req->chan[i].freq = rw_ieee80211_get_centre_frequency(channel);
        req->chan[i].band = channel > 14 ? PHY_BAND_5G : PHY_BAND_2G4;
        req->chan[i].tx_power = VIF_UNDEF_POWER;
        /* Only listen where some country forbids 2.4 GHz, and where a radar may be. */
        req->chan[i].flags = channel == 12 || channel == 13 || (channel >= 52 && channel <= 64) ? CHAN_NO_IR : 0;
    }
    return rw_msg_send(req, 0, SCANU_START_CFM, NULL);
}

/* The MAC stops at the end of its channel, answers, and then ends the scan as usual. Returns true if none ran. */
bool bk7258_wlan_cancel_scan(void)
{
    struct scan_cancel_cfm answer = {0};
    return rw_msg_send_scan_cancel_req(&answer) == 0 && answer.status != 0;
}

/* The networks of the last scan. These two need no task. */
void bk7258_wlan_networks(void (*found)(void *context, const struct network *network), void *context)
{
    SCAN_RST_UPLOAD_PTR list = sr_get_scan_results();
    if (!list)
        return;
    for (unsigned i = 0; i < list->scanu_num; ++i)
    {
        const SCAN_RST_ITEM_T *item = list->res[i];
        const struct network network = {
            .bssid = item->bssid, .elements = (const uint8_t *)(item + 1), .length = item->ie_len,
            .capabilities = item->caps, .rssi = item->level, .channel = item->channel,
        };
        found(context, &network);
    }
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    --list->ref;
    GLOBAL_INT_RESTORE();
}

/* An accepted request ends with bk7258_wlan_joined, and a network joined ends with bk7258_wlan_left. */
int bk7258_wlan_join(uint8_t vif, const char *name, uint8_t length, const uint8_t *bssid, uint8_t channel,
    const uint8_t *element, uint8_t element_length)
{
    struct sm_connect_cfm confirmed = {.status = 1};
    CONNECT_PARAM_T *join = os_zalloc(sizeof *join);
    if (!join)
        return BK_ERR_NO_MEM;
    join->flags = CONTROL_PORT_HOST | (element_length ? USE_PAIRWISE_KEY | USE_PRIVACY : 0);
    join->vif_idx = vif;
    os_memcpy(&join->bssid, bssid, sizeof join->bssid);
    join->ssid.length = length;
    os_memcpy(join->ssid.array, name, length);
    join->chan.freq = rw_ieee80211_get_centre_frequency(channel);
    join->chan.tx_power = VIF_UNDEF_POWER;
    join->ie_len = element_length;
    os_memcpy(join->ie_buf, element, element_length);
    int result = rw_msg_send_sm_connect_req(join, &confirmed);
    os_free(join);
    return result ? result : confirmed.status;
}

int bk7258_wlan_leave(uint8_t vif, uint16_t reason)
{
    DISCONNECT_PARAM_T leave = {.vif_idx = vif, .reason_code = reason};
    return rw_msg_send_sm_disconnect_req(&leave);
}

/* A CCMP key: the pairwise key of a peer, or the group key `index` for peer 0xff. */
int bk7258_wlan_add_key(uint8_t vif, uint8_t peer, uint8_t index, const uint8_t *key)
{
    struct mm_key_add_cfm added = {.status = 1};
    KEY_PARAM_T param = {.cipher_suite = MAC_CIPHER_CCMP, .sta_idx = peer, .inst_nbr = vif, .key_idx = index};
    param.key.length = 16;
    os_memcpy(param.key.array, key, 16);
    int result = rw_msg_send_key_add(&param, &added);
    return result ? result : added.status;
}

/* Lets a peer exchange more than login frames. */
int bk7258_wlan_authorize(uint8_t peer)
{
    return rw_msg_me_set_control_port_req(true, peer);
}

int bk7258_wlan_rssi(uint8_t peer)
{
    void *entry = rwm_mgmt_sta_idx2ptr(peer);
    return entry ? (int8_t)sta_mgmt_get_rssi(entry) : 0;
}

/* Time since the MAC last heard this peer, in ms, or UINT32_MAX if it never did. */
uint32_t bk7258_wlan_idle(uint8_t peer)
{
    void *entry = rwm_mgmt_sta_idx2ptr(peer);
    uint32_t heard = entry ? sta_mgmt_get_last_active(entry) : 0;
    return heard ? (bk_wifi_get_mac_time() - heard) / 1000 : UINT32_MAX;
}

/* The beacon has the traffic map, 6 bytes, at `map`. The MAC copies the beacon. */
int bk7258_wlan_start_ap(uint8_t vif, uint8_t channel, const uint8_t *beacon, uint16_t length, uint16_t map, bool secured)
{
    /* The MAC sends broadcast frames at the highest of these rates, and clients miss them at 11 Mbit/s. 5 GHz starts at
     * 6 Mbit/s. */
    const bool high_band = channel > 14;
    const uint8_t basic[] = {high_band ? 140 : 130};
    struct apm_start_cfm started = {.status = 1};
    struct apm_start_req *req = ke_msg_alloc(APM_START_REQ, TASK_APM, TASK_API, sizeof *req + length);
    if (!req)
        return BK_ERR_NO_MEM;
    req->basic_rates.length = sizeof basic;
    os_memcpy(req->basic_rates.array, basic, sizeof basic);
    req->chan.band = high_band ? PHY_BAND_5G : PHY_BAND_2G4;
    req->chan.type = PHY_CHNL_BW_20;
    req->chan.prim20_freq = req->chan.center1_freq = rw_ieee80211_get_centre_frequency(channel);
    req->bcn_addr = (uint32_t)(req + 1);
    req->bcn_len = length;
    os_memcpy(req + 1, beacon, length);
    req->tim_oft = map;
    req->tim_len = 6;
    req->bcn_int = 100;
    req->flags = CONTROL_PORT_HOST | (secured ? USE_PAIRWISE_KEY | USE_PRIVACY : 0);
    req->ctrl_port_ethertype = 0x8e88;
    req->vif_idx = vif;
    int result = rw_msg_send(req, 1, APM_START_CFM, &started);
    return result ? result : started.status;
}

int bk7258_wlan_stop_ap(uint8_t vif)
{
    return rw_msg_send_apm_stop_req(vif);
}

/* The BK7258's driver ignores the rates, and gives every client all twelve. */
int bk7258_wlan_add_client(uint8_t vif, const uint8_t *mac, uint16_t aid, const uint8_t *rates, uint8_t count, uint8_t *peer)
{
    struct me_sta_add_cfm added = {.status = 1};
    struct add_sta_st client = {.aid = aid, .sta_addr = (void *)mac, .ap_vif_idx = vif};
#ifdef CONFIG_SOC_BK7239XX
    client.supp_rates = (void *)rates;
    client.supp_rates_len = count;
#endif
    int result = rw_msg_send_me_sta_add(&client, &added);
    *peer = added.sta_idx;
    return result ? result : added.status;
}

int bk7258_wlan_remove_client(uint8_t peer)
{
    return rw_msg_send_me_sta_del(peer, false);
}

/* Asks a quiet client for a sign of life. Ends with bk7258_wlan_probed. */
int bk7258_wlan_probe_client(uint8_t vif, uint8_t peer)
{
    struct apm_probe_client_cfm probed = {.status = 1};
    int result = rw_send_apm_probe_req(vif, peer, &probed);
    return result ? result : probed.status;
}

/* Sends an Ethernet frame. Needs no task. A peer gets it with four addresses, and 0xff leaves the choice to the frame's
 * destination. The vendor passes the argument on without a use for it, because there is no callback. */
int bk7258_wlan_send(uint8_t vif, uint8_t peer, const uint8_t *frame, uint16_t length)
{
    struct pbuf *p = pbuf_alloc(PBUF_RAW_TX, length, PBUF_RAM);
    if (!p)
        return BK_ERR_NO_MEM;
    os_memcpy(p->payload, frame, length);
    int result = bmsg_tx_sender_ext(p, vif, NULL, peer == 0xff ? NULL : (void *)(peer + 1u));
    pbuf_free(p);
    return result;
}

static uint8_t four_address_peer = 0xff;    /* of the frame that the vendor is queueing */

extern int __real_rwnx_start_xmit(uint8_t vif, struct pbuf *p, BUS_MSG_T *msg);
int __wrap_rwnx_start_xmit(uint8_t vif, struct pbuf *p, BUS_MSG_T *msg)
{
    four_address_peer = (uint32_t)msg->param - 1;
    int result = __real_rwnx_start_xmit(vif, p, msg);
    four_address_peer = 0xff;
    return result;
}

extern uint8_t __real_rwm_mgmt_tx_get_staidx(uint8_t vif, void *destination);
uint8_t __wrap_rwm_mgmt_tx_get_staidx(uint8_t vif, void *destination)
{
    return four_address_peer != 0xff ? four_address_peer : __real_rwm_mgmt_tx_get_staidx(vif, destination);
}

extern int __real_fhost_txdesc_init(struct txdesc *descriptor, uint32_t *address, int *length, int count);
int __wrap_fhost_txdesc_init(struct txdesc *descriptor, uint32_t *address, int *length, int count)
{
    if (four_address_peer != 0xff)
        descriptor->host.flags |= TXU_CNTRL_USE_4ADDR;
    return __real_fhost_txdesc_init(descriptor, address, length, count);
}

/* Who sent the frame that the vendor is passing up. */
static uint8_t sender = 0xff;
static bool has_four_addresses;

uint8_t bk7258_wlan_sender(void)
{
    return sender;
}

bool bk7258_wlan_four_address(void)
{
    return has_four_addresses;
}

extern uint32_t __real_rwm_upload_data(void *received, uint32_t length);
uint32_t __wrap_rwm_upload_data(void *received, uint32_t length)
{
    const struct fhost_rx_header *header = received ? ((const struct pbuf *)received)->payload : NULL;
    sender = header ? header->flags_sta_idx : 0xff;
    has_four_addresses = header && header->flags_is_4addr;
    return __real_rwm_upload_data(received, length);
}

/* Sends an 802.11 management frame. Needs no task. */
int bk7258_wlan_send_management(uint8_t vif, const uint8_t *frame, uint16_t length)
{
    struct management *request = os_malloc(sizeof *request + length);
    if (!request)
        return BK_ERR_NO_MEM;
    request->length = length;
    request->vif = vif;
    os_memcpy(request->frame, frame, length);
    bmsg_skt_tx_sender(request);
    return BK_OK;
}


/* The MAC takes a filter only between its own jobs, which a request waits for. The vendor's monitor mode turns data frames
 * into Ethernet ones, so copy each frame as it arrives instead. */
static bool tapping;

int bk7258_wlan_tap(bool on)
{
    enum { everything = NXMAC_ACCEPT_UNICAST_BIT | NXMAC_ACCEPT_OTHER_BSSID_BIT | NXMAC_ACCEPT_ALL_BEACON_BIT |
        NXMAC_ACCEPT_PROBE_REQ_BIT | NXMAC_ACCEPT_PROBE_RESP_BIT | NXMAC_ACCEPT_DECRYPT_ERROR_FRAMES_BIT };
    if (on)
        tapping = true;
    int result = rw_msg_set_app_filter(on ? everything : 0);
    if (!on && !result)
        tapping = false;
    return result;
}

/* Holds a channel without a network. Only while the MAC has no other interface. */
static uint8_t monitor = 0xff;

int bk7258_wlan_untune(void)
{
    int result = monitor == 0xff ? 0 : rw_msg_send_remove_if(monitor);
    if (!result)
        monitor = 0xff;
    return result;
}

int bk7258_wlan_tune(const uint8_t *mac, uint8_t channel)
{
    struct mm_add_if_cfm added = {.status = 1};
    struct me_config_monitor_cfm tuned = {.chan_index = 0xff};
    struct mac_chan_op wanted = {
        .band = channel > 14 ? PHY_BAND_5G : PHY_BAND_2G4, .type = PHY_CHNL_BW_20, .tx_power = VIF_UNDEF_POWER,
    };
    wanted.prim20_freq = wanted.center1_freq = rw_ieee80211_get_centre_frequency(channel);
    int result = rw_msg_send_add_if(mac, NL80211_IFTYPE_MONITOR, false, &added);
    if (result || added.status)
        return result ? result : added.status;
    monitor = added.inst_nbr;
    result = rw_msg_send_config_monitor_req(&wanted, &tuned);
    return result ? result : tuned.chan_index == 0xff;
}

/* The vendor's rxdesc, from its library's debug information. Both chips have the same. */
struct received
{
    uint32_t upload[4], pattern, next;
    const struct payload *payload;
    uint32_t descriptor, first, last, control;
    uint16_t length, aggregate;
    uint32_t time[2], vector1[4], vector2[2], status;
};
_Static_assert(offsetof(struct received, length) == 44 && offsetof(struct received, status) == 80, "rxdesc");

struct payload
{
    uint32_t pattern;
    const struct payload *next;
    const uint8_t *first, *last;
};

extern void *vif_get_entry_by_mac_addr(const uint8_t *mac);
extern void *sta_mgmt_get_sta(const uint8_t *mac);
extern struct received *rxl_rxdesc_get(void);
extern void phy_get_channel(struct phy_channel_info *info, uint8_t index);
extern bool __real_rxu_cntrl_frame_handle(struct received *frame);

/* Where the radio is now, which during a scan is not the network's channel. The vendor's scan labels its results the same way. */
static uint8_t current_channel(void)
{
    struct phy_channel_info info;
    phy_get_channel(&info, 0);
    const uint32_t mhz = info.info1 >> 16;
    return (info.info1 & 0xff) == PHY_BAND_5G ? (mhz - 5000) / 5 : mhz == 2484 ? 14 : (mhz - 2407) / 5;
}

/* The vendor calls this for each frame, and only then drops beacons that have not changed. The header alone does not show where
 * a frame wraps around the receive buffer, but its descriptor is still the next one to read. */
int rx_mgmt_filter(uint16_t control, const void *header, uint16_t length, int8_t rssi, void *info)
{
    if (tapping)
    {
        const struct received *frame = rxl_rxdesc_get();
        if (frame && frame->payload->first == header)
            bk7258_wlan_captured(frame->payload, length, rssi, current_channel());
    }
    return 0;
}

/* The MAC would have withheld other networks' traffic without the wider filter. */
static bool is_ours(const uint8_t *header)
{
    const bool is_management = !(header[0] & 0x0c);
    const uint8_t *receiver = header + 4, *sender = header + 10;
    return receiver[0] & 1 ? is_management || sta_mgmt_get_sta(sender) : vif_get_entry_by_mac_addr(receiver) != NULL;
}

/* An access point may also send its broadcasts with four addresses to each client that bridges. Such a client then ignores
 * the ordinary ones. */
static bool is_repeated(const uint8_t *header, uint32_t status)
{
    /* Status bits 2 to 6 are 1 for a frame without encryption, 3 to 6 for a decrypted CCMP or GCMP one, and 7 for WAPI. */
    enum { to_network = 1, from_network = 2, ccmp_128 = 3, gcmp_256 = 6 };
    if ((header[0] & 0x0c) != 0x08 || !(header[1] & from_network))
        return false;
    const bool four_address = header[1] & to_network;
    if (!four_address && !(header[4] & 1))
        return false;
    void *entry = sta_mgmt_get_sta(header + 10);
    if (!entry)
        return false;
    const uint8_t peer = mac_sta_mgmt_get_staid(entry);
    if (!four_address)
        return urt_ignores_broadcast(peer, header + 16);
    const uint32_t cipher = status >> 2 & 0x1f;
    urt_four_address_heard(peer, cipher >= ccmp_128 && cipher <= gcmp_256);
    return false;
}

bool __wrap_rxu_cntrl_frame_handle(struct received *frame)
{
    /* The vendor's code discards a frame it could not decrypt, which has no success bit. */
    const uint32_t success = 1 << 13;
    if ((frame->status & success) && frame->length >= 16 &&
        ((tapping && !is_ours(frame->payload->first)) ||
         (frame->length >= 24 && is_repeated(frame->payload->first, frame->status))))
        return false;
    return __real_rxu_cntrl_frame_handle(frame);
}


/* What the host sources would call in the vendor's supplicant and access point. */

/* The MAC allocates its tables of peers here, and takes them to be clear. The table of stations has two spare entries for
 * broadcast frames. */
extern uint8_t g_wifi_mac_sta_max_num;
extern void *sta_info_tab, *sta_stats, *td_sta_env, *txl_buffer_control_desc;
extern void __real_me_strategy_mem_init(void);

#ifdef CONFIG_SOC_BK7239XX
enum { station_bytes = 616 };
#else
enum { station_bytes = 568 };
#endif

void __wrap_me_strategy_mem_init(void)
{
    __real_me_strategy_mem_init();
    const unsigned stations = g_wifi_mac_sta_max_num;
    os_memset(sta_info_tab, 0, (stations + 2) * station_bytes);
    os_memset(sta_stats, 0, stations * 240);
    os_memset(td_sta_env, 0, stations * 3);
    os_memset(txl_buffer_control_desc, 0, stations * 64);
}

/* Completes bk7258_wlan_send_management in the MAC's own thread. */
int hapd_intf_ke_rx_handle(int context)
{
    struct management *request = (struct management *)context;
    struct sk_buff *skb = alloc_skb_for_tx_mgmt(request->length);
    if (skb)
    {
        os_memcpy(skb->msdu_ptr, request->frame, request->length);
        skb->sta_idx = 0xff;
        skb->vif_idx = request->vif;
        rwnx_start_xmit_mgmt(skb);
    }
    os_free(request);
    return BK_OK;
}

/* Failure leaves the data with the caller. */
int wpa_ctrl_event(int event, void *data)
{
    if (event == WPA_CTRL_EVENT_SCAN_RESULTS)
        bk7258_wlan_scanned();
    return BK_FAIL;
}

int wpa_ctrl_event_copy(int event, void *data, int length)
{
    if (event == WPA_CTRL_EVENT_CONNECT_IND)
    {
        const struct sm_connect_ind *joined = data;
        bk7258_wlan_joined(joined->status_code, (const uint8_t *)&joined->bssid, joined->ap_idx);
    }
    else if (event == WPA_CTRL_EVENT_DISCONNECT_IND)
        bk7258_wlan_left(((const struct sm_disconnect_ind *)data)->reason_code);
    else if (event == WPA_CTRL_EVENT_PROBE_STATUS)
    {
        const struct apm_probe_client_ind *probed = data;
        bk7258_wlan_probed(probed->sta_idx, probed->client_present);
    }
    return BK_OK;
}
