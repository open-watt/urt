#include "include.h"
#include "rw_pub.h"
#include "rw_msdu.h"
#include "rw_msg_rx.h"
#include "ke_msg.h"
#include "mm_task.h"
#include "me_task.h"
#include "sm_task.h"
#include "scanu_task.h"
#include "scan_task.h"
#include "scanu.h"
#include "txu_cntrl.h"
#include "mac_frame.h"
#include "mac_common.h"
#if defined(BEKEN_NATIVE)
#include <string.h>
#define os_memcpy memcpy
#define os_memset memset
#else
#include "mem_pub.h"
#include "str_pub.h"
#endif
#include "sa_station.h"
#include "rw_ieee80211.h"
#include "sta_mgmt.h"
#include "vif_mgmt.h"
#include "sm.h"
#include "ke_event.h"
#include "ke_task.h"
#include "hal_machw.h"
#include "phy.h"
#include "txl_cntrl.h"
#include "txl_buffer.h"
#include "rxl_cntrl.h"
#include "rxu_cntrl.h"
#include "rx_swdesc.h"
#include "hal_desc.h"
#include "reg_mac_core.h"
#include "mm.h"
#include "rc.h"
#include <stddef.h>

_Static_assert(sizeof(struct key_info_tag) == 104, "librwnx key ABI");
#if defined(BEKEN_NATIVE)
_Static_assert(offsetof(struct rc_sta_stats, retry) == 164 && offsetof(struct sta_info_tag, pol_tbl.upd_field) == 256, "librwnx rate control ABI");
#endif
_Static_assert(sizeof(struct sta_info_tag) == 440 && offsetof(struct sta_info_tag, sta_sec_info) == 40, "librwnx STA key ABI");
#if defined(BEKEN_NATIVE)
_Static_assert(sizeof(struct vif_info_tag) == 1056 && offsetof(struct vif_info_tag, key_info) == 400, "librwnx VIF key ABI");
#else
_Static_assert(sizeof(struct vif_info_tag) == 840 && offsetof(struct vif_info_tag, key_info) == 392, "librwnx VIF key ABI");
#endif

enum
{
    OW_RW_OTHER = 0,
    OW_RW_ADD_IF_CFM,
    OW_RW_SCANU_START_CFM,
    OW_RW_BEACON_LOSE_IND,
    OW_RW_AUTH_FAIL_IND,
    OW_RW_ASSOC_FAIL_IND,
    OW_RW_DISASSOC_IND,
    OW_RW_CONNECT_CFM,
    OW_RW_CONNECT_IND,
    OW_RW_DISCONNECT_IND,
    OW_RW_KEY_ADD_CFM,
    OW_RW_CONTROL_PORT_CFM,
    OW_RW_RESET_CFM,
    OW_RW_CONFIG_CFM,
    OW_RW_CHANNEL_CONFIG_CFM,
    OW_RW_START_CFM,
};

extern bool __real_txl_cntrl_push(struct txdesc *txdesc, uint8_t access_category);
extern uint32_t __real_rwm_upload_data(RW_RXIFO_PTR rx_info);
extern uint8_t __real_rxu_cntrl_frame_handle(struct rx_swdesc *frame);
extern void urt_raw_rx_frame(const struct rx_pbd *first, uint32_t length, int8_t rssi);
extern void ke_msg_send(void const *param_ptr);
extern struct co_list rw_msg_rx_head;
extern void rwnx_handle_recv_msg(struct ke_msg *msg);
extern void urt_wifi_message(struct ke_msg *msg);
extern void urt_wifi_login_sent(bool delivered);
extern void rwm_flush_rx_list(void);
extern void __real_sta_mgmt_add_key(const struct mm_key_add_req *req, uint8_t hw_key_idx);
extern void __real_vif_mgmt_add_key(const struct mm_key_add_req *req, uint8_t hw_key_idx);

struct OwKeyRequest
{
    struct mm_key_add_req key;
    struct
    {
        uint32_t low;
        uint16_t high;
    } rsc;
};

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "librwnx replay counter byte order");
_Static_assert(sizeof(struct OwKeyRequest) == 52 && offsetof(struct OwKeyRequest, rsc) == 44, "key request ABI");
_Static_assert(offsetof(struct ke_msg, param) % _Alignof(struct OwKeyRequest) == 0, "key request alignment");
_Static_assert(_Alignof(struct ke_msg) >= _Alignof(struct OwKeyRequest), "message allocation alignment");

static void install_rsc(const struct mm_key_add_req *req, struct key_info_tag *key)
{
    if (ke_param2msg(req)->param_len != sizeof(struct OwKeyRequest))
        return;
    const struct OwKeyRequest *request = (const struct OwKeyRequest *)req;
    uint64_t pn = request->rsc.low | ((uint64_t)request->rsc.high << 32);
    for (unsigned tid = 0; tid < TID_MAX; ++tid)
        key->rx_pn[tid] = pn;
}

void __wrap_sta_mgmt_add_key(const struct mm_key_add_req *req, uint8_t hw_key_idx)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    __real_sta_mgmt_add_key(req, hw_key_idx);
    install_rsc(req, &sta_info_tab[req->sta_idx].sta_sec_info.key_info);
    GLOBAL_INT_RESTORE();
}

void __wrap_vif_mgmt_add_key(const struct mm_key_add_req *req, uint8_t hw_key_idx)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    __real_vif_mgmt_add_key(req, hw_key_idx);
    install_rsc(req, &vif_info_tab[req->inst_nbr].key_info[req->key_idx]);
    GLOBAL_INT_RESTORE();
}

#if defined(BEKEN_NATIVE)
extern void __real_vif_mgmt_unregister(uint8_t vif_idx);

// Unregistering clears the interface's beacon callback. A beacon still being sent would never count
// as confirmed, and the library stops for good at the next beacon of another access point.
void __wrap_vif_mgmt_unregister(uint8_t vif_idx)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    if (vif_info_tab[vif_idx].type == VIF_AP)
    {
        txl_cntrl_halt_ac(AC_BCN);
        txl_cntrl_flush_ac(AC_BCN, DESC_DONE_SW_TX_BIT);
    }
    __real_vif_mgmt_unregister(vif_idx);
    GLOBAL_INT_RESTORE();
}
#endif

static bool tx_tracking;
static bool tx_admitted;
static bool tx_confirming;
static int8_t rx_rssi;
static uint8_t rx_station;
static bool rx_four_address;

int urt_rw_receive(void)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    struct ke_msg *msg = (struct ke_msg *)co_list_pop_front(&rw_msg_rx_head);
    GLOBAL_INT_RESTORE();
    if (!msg)
        return 0;

#if defined(BEKEN_NATIVE)
    // The SDK's host dispatcher forwards these events to its own supplicant
    // task. uRT owns association and copies scan data before freeing the message.
    if (msg->id == SCANU_RESULT_IND && msg->param_len >= offsetof(SCAN_IND_T, payload))
    {
        extern void urt_scan_frame(const uint8_t *, uint16_t, uint16_t, int8_t);
        const SCAN_IND_T *ind = (const SCAN_IND_T *)msg->param;
        if (ind->length <= msg->param_len - offsetof(SCAN_IND_T, payload))
            urt_scan_frame((const uint8_t *)ind->payload, ind->length, ind->center_freq, ind->rssi);
    }
#else
    rwnx_handle_recv_msg(msg);
#endif
    urt_wifi_message(msg);
    ke_msg_free(msg);
    return 1;
}

static void login_sent(void *param)
{
    const struct txdesc *txdesc = param;
    urt_wifi_login_sent((txdesc->lmac.hw_desc->thd.statinfo & FRAME_SUCCESSFUL_TX_BIT) != 0);
}

#if defined(BEKEN_NATIVE)
_Static_assert(offsetof(struct txdesc, umac.buf_control) == 68, "librwnx transmit descriptor ABI");
#if CFG_SOC_NAME == SOC_BK7238
_Static_assert(sizeof(struct txl_buffer_control) == 80, "librwnx buffer control ABI");
#else
_Static_assert(sizeof(struct txl_buffer_control) == 64, "librwnx buffer control ABI");
#endif

/* The library sends ARP, DHCP, login and repeated frames at the lowest rate. It copies the station's key, acknowledgement
 * policy and rates to a single record for that, so queueing a frame would change one to another station that is still waiting. */
static void keep_lowest_rate(struct txdesc *txdesc)
{
    static struct txl_buffer_control controls[NX_REMOTE_STA_MAX + NX_VIRT_DEV_MAX];
    const uint8_t station = txdesc->host.staid;
    if (!(txdesc->host.flags & (TXU_CNTRL_LOWEST_RATE | TXU_CNTRL_RETRY)) || station >= sizeof(controls) / sizeof(controls[0]))
        return;
    controls[station] = *txdesc->umac.buf_control;
    txdesc->umac.buf_control = &controls[station];
}

#if CFG_SOC_NAME == SOC_BK7238
_Static_assert(offsetof(struct txdesc, host.pn) == 34 && offsetof(struct key_info_tag, tx_pn) == 72, "librwnx packet number ABI");
_Static_assert(NX_TXDESC_CNT2 <= TX_MIN_DOWNLOAD_CNT, "a full queue would encrypt frames after they were queued");

/* When a station does not acknowledge a frame the library queues it again with the packet number it had. The station takes
 * it for a replay if a later frame has arrived since. The library encrypts the repeat with the station's present key before
 * the push returns, so the new number comes from that key. */
static void renew_packet_number(struct txdesc *txdesc)
{
    if (!(txdesc->host.flags & TXU_CNTRL_RETRY) || txdesc->host.staid >= NX_REMOTE_STA_MAX)
        return;
    struct key_info_tag **current = sta_info_tab[txdesc->host.staid].sta_sec_info.cur_key;
    struct key_info_tag *key = current ? *current : NULL;
    if (!key)
        return;
    const uint64_t number = ++key->tx_pn;
    os_memcpy(txdesc->host.pn, &number, 6);
}
#endif

/* The library resets the MAC when it finds it stuck, and would drop the frames that were waiting. */
static struct co_list held_frames;
static bool holding_frames;

/* Nobody acknowledges an access point's broadcast. One that goes to a single station, or to an access point, is acknowledged. */
static bool is_delivered(const struct txdesc *txdesc)
{
    const bool is_broadcast = txdesc->host.staid >= NX_REMOTE_STA_MAX;
    return txdesc->lmac.hw_desc->thd.statinfo & (is_broadcast ? DESC_DONE_TX_BIT : FRAME_SUCCESSFUL_TX_BIT);
}

void __real_rwm_tx_confirm(void *param);
void __wrap_rwm_tx_confirm(void *param)
{
    struct txdesc *txdesc = param;
    MSDU_NODE_T *node = txdesc ? txdesc->host.msdu_node : NULL;
    enum { max_repeats = 4 }; // resets can follow each other closely
    if (holding_frames && node && !(txdesc->host.flags & TXU_CNTRL_MGMT) && (uintptr_t)node->args < max_repeats &&
        !is_delivered(txdesc))
    {
        node->args = (void *)((uintptr_t)node->args + 1); // unused by the library for frames that uRT sends
        co_list_push_back(&held_frames, &txdesc->list_hdr);
        return;
    }
    __real_rwm_tx_confirm(param);
}

void __real_rwnxl_reset_handle(int reason);
void __wrap_rwnxl_reset_handle(int reason)
{
    co_list_init(&held_frames);
    holding_frames = true;
    __real_rwnxl_reset_handle(reason);
    holding_frames = false;

    struct txdesc *txdesc;
    while ((txdesc = (struct txdesc *)co_list_pop_front(&held_frames)) != NULL)
    {
        txdesc->lmac.hw_desc->cfm.status = 0;
        txl_cntrl_inc_pck_cnt();
        txu_cntrl_push(txdesc, txdesc->host.access_category);
    }
}
#endif

bool __wrap_txl_cntrl_push(struct txdesc *txdesc, uint8_t access_category)
{
#if defined(BEKEN_NATIVE)
    keep_lowest_rate(txdesc);
#if CFG_SOC_NAME == SOC_BK7238
    renew_packet_number(txdesc);
#endif
    txdesc->host.access_category = access_category;
#endif
    if (tx_confirming)
    {
        txdesc->host.callback = (mgmt_tx_cb_t)login_sent;
        txdesc->host.param = txdesc;
    }
    // The pinned SDK returns false even when the descriptor reaches the TX queue.
    if (tx_tracking)
        tx_admitted = true;
    return __real_txl_cntrl_push(txdesc, access_category);
}

#if defined(BEKEN_NATIVE)
uint8_t __real_me_check_rc(uint8_t sta_idx, bool *tx_ampdu);

#if CFG_SOC_NAME == SOC_BK7238
/* The library asks for eight tries at the first rate. Three leaves twelve for the second. */
void __real_me_update_buffer_control(struct sta_info_tag *station, struct umacdesc *desc);
void __wrap_me_update_buffer_control(struct sta_info_tag *station, struct umacdesc *desc)
{
    __real_me_update_buffer_control(station, desc);
    const struct sta_pol_tbl_cntl *policy = &station->pol_tbl;
    struct tx_policy_tbl *table = &policy->buf_ctrl[policy->buf_ctrl_idx]->policy_tbl;
    table->ratecntrlinfo[0] = (table->ratecntrlinfo[0] & ~N_RETRY_RCX_MASK) | 2u << N_RETRY_RCX_OFT;
}
#endif

/* Rate control would credit its first rate with frames that were sent at the lowest one, and never leave a rate that
 * fails. The MAC also sends a frame more times at each rate than its rate control counts, which would blame good rates
 * for the failures of a bad one. */
void __wrap_me_tx_cfm_singleton(struct txdesc *txdesc)
{
    enum { sent = 3, counted = 2 };
    if (txdesc->host.flags & (TXU_CNTRL_LOWEST_RATE | TXU_CNTRL_RETRY))
        return;
    const uint32_t status = txdesc->lmac.hw_desc->cfm.status;
    const bool failed = (status & RETRY_LIMIT_REACHED_BIT) != 0;
    const uint32_t sent_in_vain = ((status & NUM_MPDU_RETRIES_MSK) >> NUM_MPDU_RETRIES_OFT) + failed;
    uint32_t failures = sent_in_vain / sent * counted + (sent_in_vain % sent != 0);
#if CFG_SOC_NAME == SOC_BK7238
    const uint32_t most = 2 * counted - !failed;
    if (failures > most)
        failures = most;
#endif
    rc_update_counters(txdesc->host.staid, failures + !failed, failures, false, false);
}

static void retry_rates(const struct rc_sta_stats *stats, uint16_t rates[RATE_CONTROL_STEPS])
{
    for (uint32_t i = 0; i < RATE_CONTROL_STEPS; ++i)
        rates[i] = stats->rate_stats[stats->retry[i].idx].rate_config;
}

/* Rate control sorts its samples, then looks for a change in the positions it picked instead of their rates. The MAC
 * would keep sending at the old ones. */
uint8_t __wrap_me_check_rc(uint8_t sta_idx, bool *tx_ampdu)
{
    if (sta_idx >= NX_REMOTE_STA_MAX || !sta_info_tab[sta_idx].pol_tbl.sta_stats)
        return __real_me_check_rc(sta_idx, tx_ampdu);
    struct sta_pol_tbl_cntl *policy = &sta_info_tab[sta_idx].pol_tbl;
    uint16_t before[RATE_CONTROL_STEPS], after[RATE_CONTROL_STEPS];
    retry_rates(policy->sta_stats, before);
    const uint8_t step = __real_me_check_rc(sta_idx, tx_ampdu);
#if CFG_SOC_NAME == SOC_BK7238
    // The MAC only uses the first two rates. Both can be untried guesses that fail, and then nothing better is ever tried.
    struct rc_sta_stats *stats = policy->sta_stats;
    const bool is_proven = stats->rate_stats[stats->retry[2].idx].probability > UINT16_MAX / 2;
    stats->retry[1] = stats->retry[is_proven ? 2 : 3];
#endif
    retry_rates(policy->sta_stats, after);
    for (uint32_t i = 0; i < RATE_CONTROL_STEPS; ++i)
        if (before[i] != after[i])
            policy->upd_field |= CO_BIT(STA_MGMT_POL_UPD_RATE);
    return step;
}
#endif

uint32_t __wrap_rwm_upload_data(RW_RXIFO_PTR rx_info)
{
    rx_rssi = rx_info->rssi;
    rx_station = rx_info->sta_idx;
    rx_four_address = rx_info->rx_dmadesc_flags & RX_FLAGS_4_ADDR_BIT;
    return __real_rwm_upload_data(rx_info);
}

int __wrap_bmsg_ioctl_sender(void *arg)
{
    ke_msg_send(arg);
    return 0;
}

static void discard_messages(struct co_list *list)
{
    struct ke_msg *msg;
    while ((msg = (struct ke_msg *)co_list_pop_front(list)) != NULL)
        ke_msg_free(msg);
}

void urt_rw_mac_quiesce(void)
{
    GLOBAL_INT_DECLARATION();
    GLOBAL_INT_DISABLE();
    hal_machw_stop();
    phy_stop();
    // Suppress management-frame retries while TX reset retires their callbacks.
    ke_state_set(TASK_SM, SM_IDLE);
    txl_reset();
    rxl_reset();
    if (sm_env.connect_param)
    {
        ke_msg_free(ke_param2msg(sm_env.connect_param));
        sm_env.connect_param = NULL;
    }
    if (sm_env.connect_ind)
    {
        ke_msg_free(ke_param2msg(sm_env.connect_ind));
        sm_env.connect_ind = NULL;
    }
    discard_messages(&sm_env.bss_config);
    scanu_init();
#if !defined(BEKEN_NATIVE)
    sr_release_scan_results(sr_get_scan_results());
#endif
    rwm_flush_rx_list();
    ke_flush();
    discard_messages(&rw_msg_rx_head);
    GLOBAL_INT_RESTORE();
}

int urt_rw_mac_step(unsigned step)
{
    switch (step)
    {
    case 0: return rw_msg_send_reset();
    case 1: return rw_msg_send_me_config_req();
    case 2: return rw_msg_send_me_chan_config_req();
    case 3: return rw_msg_send_start();
    default: return -1;
    }
}

int urt_rw_add_if(const uint8_t mac[6])
{
    return rw_msg_send_add_if(mac, NL80211_IFTYPE_STATION, 0, NULL);
}

int urt_rw_scan(uint8_t vif_idx, const uint8_t *ssid, uint8_t ssid_len)
{
#if defined(BEKEN_NATIVE)
    // Submit directly. rw_msg_send_scanu_req also wakes the vendor WPA task.
    struct scanu_start_req *req = ke_msg_alloc(SCANU_START_REQ, TASK_SCANU, TASK_API, sizeof(*req));
    if (!req)
        return -1;
    os_memset(req, 0, sizeof(*req));
    req->vif_idx = vif_idx;
    req->need_cancel_scan = ssid_len != 0;
    rw_ieee80211_init_scan_chan(req);
    os_memset(&req->bssid, 0xff, sizeof(req->bssid));
    req->ssid_cnt = 1;
    if (ssid_len > sizeof(req->ssid[0].array))
        ssid_len = sizeof(req->ssid[0].array);
    req->ssid[0].length = ssid_len;
    if (ssid_len)
        os_memcpy(req->ssid[0].array, ssid, ssid_len);
    ke_msg_send(req);
    return 0;
#else
    SCAN_PARAM_T p;
    os_memset(&p, 0, sizeof(p));
    p.vif_idx = vif_idx;
    p.num_ssids = 1;
    if (ssid_len > sizeof(p.ssids[0].array))
        ssid_len = sizeof(p.ssids[0].array);
    p.ssids[0].length = ssid_len;
    if (ssid_len)
        os_memcpy(p.ssids[0].array, ssid, ssid_len);
    os_memset(&p.bssid, 0xff, sizeof(p.bssid));
    return rw_msg_send_scanu_req(&p);
#endif
}

int urt_rw_transfer(uint8_t vif_idx, uint8_t *buf, uint32_t len)
{
    tx_admitted = false;
    tx_tracking = true;
    rwm_transfer(vif_idx, buf, len, 0, NULL);
    tx_tracking = false;
    return tx_admitted ? 0 : -1;
}

#if defined(BEKEN_NATIVE)
/* rwm_transfer chooses the station by the frame's destination, which here may be a device behind it. */
int urt_rw_transfer_four_address(uint8_t vif_idx, uint8_t sta_idx, uint8_t *buf, uint32_t len)
{
    MSDU_NODE_T *node = rwm_tx_node_alloc(len);
    if (!node)
        return -1;
    rwm_tx_msdu_renew(buf, len, node->msdu_ptr);
    node->vif_idx = vif_idx;
    node->sta_idx = sta_idx;
    node->sync = 0;
    node->args = NULL;
    tx_admitted = false;
    tx_tracking = true;
    rwm_transfer_node(node, TXU_CNTRL_USE_4ADDR);
    tx_tracking = false;
    return tx_admitted ? 0 : -1;
}
#endif

int urt_rw_send_login(uint8_t vif_idx, uint8_t *buf, uint32_t len)
{
    tx_confirming = true;
    const int result = urt_rw_transfer(vif_idx, buf, len);
    tx_confirming = false;
    return result;
}

int8_t urt_rw_get_rssi(void)
{
    return rx_rssi;
}

uint8_t urt_rw_rx_station(void)
{
    return rx_station;
}

bool urt_rw_rx_four_address(void)
{
    return rx_four_address;
}

int urt_rw_connect(uint8_t vif_idx, const uint8_t *ssid, uint8_t ssid_len, const uint8_t *bssid, const uint8_t *ie, uint16_t ie_len, int psk, int8_t *rssi, uint8_t *channel)
{
    CONNECT_PARAM_T c;
    struct mac_scan_result *bss;
    os_memset(&c, 0, sizeof(c));

    if (ssid_len > sizeof(c.ssid.array))
        return -1;

    c.vif_idx = vif_idx;
    c.ssid.length = ssid_len;
    os_memcpy(c.ssid.array, ssid, ssid_len);

    if (bssid)
    {
        os_memcpy(&c.bssid, bssid, sizeof(c.bssid));
        bss = scanu_search_by_bssid(&c.bssid);
    }
    else
        bss = scanu_search_by_ssid(&c.ssid);
    if (!bss || !bss->chan)
        return -2;
    if (!bssid)
        c.bssid = bss->bssid;

    c.chan = *bss->chan;
    if (c.chan.tx_power == 0)
        c.chan.tx_power = 10;
    c.flags = CONTROL_PORT_HOST | (psk ? WPA_WPA2_IN_USE : 0);
    c.auth_type = MAC_AUTH_ALGO_OPEN;
    if (ie_len > sizeof(c.ie_buf))
        return -1;
    c.ie_len = ie_len;
    if (ie_len)
        os_memcpy(c.ie_buf, ie, ie_len);

    *rssi = bss->rssi;
    *channel = (uint8_t)rw_ieee80211_get_chan_id(c.chan.freq);
    return rw_msg_send_sm_connect_req(&c, NULL);
}

int urt_rw_disconnect(uint8_t vif_idx, uint16_t reason)
{
    struct sm_disconnect_req *req = ke_msg_alloc(SM_DISCONNECT_REQ, TASK_SM, TASK_API, sizeof(struct sm_disconnect_req));
    if (!req)
        return -1;
    req->reason_code = reason;
    req->vif_idx = vif_idx;
    return rw_msg_send(req, SM_DISCONNECT_CFM, NULL);
}

int urt_rw_key_add_ccmp(uint8_t vif_idx, uint8_t sta_idx, uint8_t key_idx, const uint8_t *key, uint8_t len, const uint8_t rsc[6])
{
    if (!key || !rsc || len != 16 || vif_idx >= NX_VIRT_DEV_MAX || (sta_idx != 0xff && sta_idx >= STA_MAX) || key_idx >= MAC_DEFAULT_KEY_COUNT)
        return -1;
    struct OwKeyRequest *req = ke_msg_alloc(MM_KEY_ADD_REQ, TASK_MM, TASK_API, sizeof(struct OwKeyRequest));
    if (!req)
        return -1;
    os_memset(req, 0, sizeof(*req));
    req->key.cipher_suite = MAC_RSNIE_CIPHER_CCMP;
    req->key.sta_idx = sta_idx;
    req->key.inst_nbr = vif_idx;
    req->key.key_idx = key_idx;
    req->key.key.length = len;
    os_memcpy(req->key.key.array, key, len);
    os_memcpy(&req->rsc, rsc, 6);
    ke_msg_send(req);
    return 0;
}

void urt_rw_monitor_start(uint8_t channel)
{
    uint16_t frequency = channel == 14 ? 2484 : 2407 + 5 * channel;
    phy_set_channel(PHY_BAND_2G4, PHY_CHNL_BW_20, frequency, frequency, 0, PHY_PRIM);
    hal_machw_enter_monitor_mode();
    mm_active();
}

#if defined(BEKEN_NATIVE)
static bool tapping;

_Static_assert(sizeof(struct rx_pbd) == 20 && offsetof(struct rx_pbd, bufstatinfo) == 16 && NX_RX_PAYLOAD_LEN == 512, "librwnx receive buffer ABI");
_Static_assert(RX_PD_LASTBUF == 1 && RX_PD_DONE == 2, "librwnx receive buffer status");

/* The vendor's monitor mode takes received frames away from the network stack.
 * Copying each one as it arrives leaves the access point and station working. */
void urt_rw_tap(bool enable)
{
    enum { everything = NXMAC_ACCEPT_UNICAST_BIT | NXMAC_ACCEPT_OTHER_BSSID_BIT | NXMAC_ACCEPT_ALL_BEACON_BIT |
        NXMAC_ACCEPT_PROBE_REQ_BIT | NXMAC_ACCEPT_PROBE_RESP_BIT | NXMAC_ACCEPT_DECRYPT_ERROR_FRAMES_BIT };
    tapping = enable;
    mm_rx_filter_app_set(enable ? everything : 0);
}

/* The MAC would have withheld other networks' traffic without the wider filter. */
static bool is_ours(const struct mac_hdr *header, uint32_t status)
{
    const uint32_t decryption = status & RX_HD_DECRSTATUS;
    if (decryption == RX_HD_DECR_ICVFAIL || decryption == RX_HD_DECR_CCMPFAIL)
        return false;
    const uint8_t *receiver = (const uint8_t *)&header->addr1;
    if (receiver[0] & 1)
        return (header->fctl & MAC_FCTRL_TYPE_MASK) == MAC_FCTRL_MGT_T || sta_mgmt_get_sta((const uint8_t *)&header->addr2);
    return vif_get_entry_by_mac_addr((struct mac_addr *)&header->addr1) != NULL;
}

extern void urt_four_address_heard(uint8_t station, bool encrypted);
extern bool urt_ignores_broadcast(uint8_t station, const uint8_t *source);

/* An access point may also send its broadcasts with four addresses to each client that bridges. Such a client then ignores
 * the ordinary ones. */
static bool is_repeated(const struct mac_hdr *header, uint32_t status)
{
    if ((header->fctl & MAC_FCTRL_TYPE_MASK) != MAC_FCTRL_DATA_T || !(header->fctl & MAC_FCTRL_FROMDS))
        return false;
    const bool four_address = (header->fctl & MAC_FCTRL_TODS) != 0;
    if (!four_address && !(*(const uint8_t *)&header->addr1 & 1))
        return false;
    const struct sta_info_tag *sender = sta_mgmt_get_sta((const uint8_t *)&header->addr2);
    if (!sender)
        return false;
    if (!four_address)
        return urt_ignores_broadcast(sender->staid, (const uint8_t *)&header->addr3);
    urt_four_address_heard(sender->staid, (status & RX_HD_DECRSTATUS) == RX_HD_DECR_CCMPSUCCESS);
    return false;
}

uint8_t __wrap_rxu_cntrl_frame_handle(struct rx_swdesc *frame)
{
    const struct rx_hd *descriptor = &frame->dma_hdrdesc->hd;
    if (descriptor->statinfo & RX_HD_SUCCESS)
    {
        const struct rx_pbd *part = (const struct rx_pbd *)descriptor->first_pbd_ptr;
        if (tapping)
            urt_raw_rx_frame(part, descriptor->frmlen, (int8_t)(descriptor->recvec1c >> 24));
        if (part && (part->bufstatinfo & RX_PD_DONE) && descriptor->frmlen >= offsetof(struct mac_hdr, addr3))
        {
            const struct mac_hdr *header = (const struct mac_hdr *)part->datastartptr;
            if ((tapping && !is_ours(header, descriptor->statinfo)) ||
                (descriptor->frmlen >= sizeof(struct mac_hdr) && is_repeated(header, descriptor->statinfo)))
                return 0;
        }
    }
    return __real_rxu_cntrl_frame_handle(frame);
}
#endif

int urt_rw_control_port(uint8_t sta_idx, int open)
{
    return rw_msg_me_set_control_port_req(open ? 1 : 0, sta_idx);
}

int urt_rw_classify(const struct ke_msg *m)
{
    switch (m->id)
    {
    case MM_ADD_IF_CFM:
        return OW_RW_ADD_IF_CFM;
    case SCANU_START_CFM:
        return OW_RW_SCANU_START_CFM;
    case SM_BEACON_LOSE_IND:
        return OW_RW_BEACON_LOSE_IND;
    case SM_AUTHEN_FAIL_IND:
        return OW_RW_AUTH_FAIL_IND;
    case SM_ASSOC_FAIL_INID:
        return OW_RW_ASSOC_FAIL_IND;
    case SM_DISASSOC_IND:
        return OW_RW_DISASSOC_IND;
    case SM_CONNECT_CFM:
        return OW_RW_CONNECT_CFM;
    case SM_CONNECT_IND:
        return OW_RW_CONNECT_IND;
    case SM_DISCONNECT_IND:
        return OW_RW_DISCONNECT_IND;
    case MM_KEY_ADD_CFM:
        return OW_RW_KEY_ADD_CFM;
    case ME_SET_CONTROL_PORT_CFM:
        return OW_RW_CONTROL_PORT_CFM;
    case MM_RESET_CFM:
        return OW_RW_RESET_CFM;
    case ME_CONFIG_CFM:
        return OW_RW_CONFIG_CFM;
    case ME_CHAN_CONFIG_CFM:
        return OW_RW_CHANNEL_CONFIG_CFM;
    case MM_START_CFM:
        return OW_RW_START_CFM;
    default:
        return OW_RW_OTHER;
    }
}

void urt_rw_add_if_cfm(const struct ke_msg *m, uint8_t *status, uint8_t *vif_idx)
{
    const struct mm_add_if_cfm *c = (const struct mm_add_if_cfm *)m->param;
    *status = c->status;
    *vif_idx = c->inst_nbr;
}

void urt_rw_scanu_start_cfm(const struct ke_msg *m, uint8_t *status, uint8_t *vif_idx)
{
    const struct scanu_start_cfm *c = (const struct scanu_start_cfm *)m->param;
    *status = c->status;
    *vif_idx = c->vif_idx;
}

void urt_rw_connect_cfm(const struct ke_msg *m, uint8_t *status)
{
    const struct sm_connect_cfm *c = (const struct sm_connect_cfm *)m->param;
    *status = c->status;
}

void urt_rw_connect_ind(const struct ke_msg *m, uint16_t *status, uint8_t *vif_idx, uint8_t *ap_idx, uint8_t bssid[6])
{
#if defined(BEKEN_NATIVE)
    const struct sm_connect_ind *c = (const struct sm_connect_ind *)m->param;
#else
    const struct sm_connect_indication *c = (const struct sm_connect_indication *)m->param;
#endif
    *status = c->status_code;
    *vif_idx = c->vif_idx;
    *ap_idx = c->ap_idx;
    os_memcpy(bssid, &c->bssid, 6);
}

void urt_rw_disconnect_ind(const struct ke_msg *m, uint8_t *vif_idx, uint16_t *reason)
{
    const struct sm_disconnect_ind *c = (const struct sm_disconnect_ind *)m->param;
    *vif_idx = c->vif_idx;
    *reason = c->reason_code;
}

void urt_rw_fail_ind(const struct ke_msg *m, uint16_t *status)
{
    const struct sm_fail_stat *c = (const struct sm_fail_stat *)m->param;
    *status = c->status;
}

void urt_rw_key_add_cfm(const struct ke_msg *m, uint8_t *status)
{
    const struct mm_key_add_cfm *c = (const struct mm_key_add_cfm *)m->param;
    *status = c->status;
}
