#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "include/wifi_mgmr_ext.h"

/* Only the ABI used by libwifi6's net_al.o. RX descriptors belong to the
 * radio. TX descriptors live in the headroom requested by net_buf_tx_alloc.
 * lwIP's ip4_addr_t is one uint32_t here, and its enums are unsigned. */
extern void *rtos_malloc(unsigned);
extern void rtos_free(void *);
enum { PBUF_REF = 65, CUSTOM = 2 };
struct pbuf {
    struct pbuf *next;
    uint8_t *payload;
    uint16_t tot_len, len;
    uint8_t type, flags, ref, index;
};
struct rx_buffer {
    struct pbuf packet;
    void (*release)(struct pbuf *);
};
_Static_assert(offsetof(struct pbuf, payload) == 4 && offsetof(struct pbuf, tot_len) == 8 &&
               offsetof(struct pbuf, len) == 10 && offsetof(struct pbuf, type) == 12 &&
               offsetof(struct pbuf, flags) == 13 && offsetof(struct pbuf, ref) == 14 &&
               sizeof(struct pbuf) == 16, "packet ABI");
_Static_assert(offsetof(struct rx_buffer, release) == 16, "RX callback ABI");

struct pbuf *pbuf_alloced_custom(unsigned layer, uint16_t length, unsigned type,
                                struct pbuf *packet, void *payload, uint16_t capacity)
{
    *packet = (struct pbuf){ .payload = payload, .tot_len = length, .len = length,
                            .type = type, .flags = CUSTOM, .ref = 1 };
    return packet;
}

/* The radio cannot transmit from OCRAM, so its frames use the rest of its own RAM. */
enum { FRAME_SIZE = 2048 };
extern uint8_t __wifi_bss_end[], __wifi_ram_end[];
static uint32_t frames_used;

static struct pbuf *frame_alloc(unsigned size)
{
    unsigned count = (__wifi_ram_end - __wifi_bss_end) / FRAME_SIZE;
    for (unsigned i = 0; size <= FRAME_SIZE && i < count && i < 32; ++i)
        if (!(frames_used & 1u << i)) {
            frames_used |= 1u << i;
            return (struct pbuf *)(__wifi_bss_end + i * FRAME_SIZE);
        }
    return NULL;
}

static void frame_free(struct pbuf *p)
{
    frames_used &= ~(1u << ((uint8_t *)p - __wifi_bss_end) / FRAME_SIZE);
}

struct pbuf *pbuf_alloc(unsigned headroom, uint16_t length, unsigned type)
{
    /* fhost_rx_resend attaches the original RX payload to a reference tail. */
    if (type == PBUF_REF) {
        struct pbuf *ref = rtos_malloc(sizeof(*ref));
        if (ref)
            *ref = (struct pbuf){ .tot_len = length, .len = length, .type = PBUF_REF, .ref = 1 };
        return ref;
    }
    headroom = (headroom + 3) & ~3u;
    struct pbuf *p = frame_alloc(sizeof(*p) + headroom + length);
    if (p)
        *p = (struct pbuf){ .payload = (uint8_t *)(p + 1) + headroom,
                           .tot_len = length, .len = length, .type = type, .ref = 1 };
    return p;
}

void pbuf_ref(struct pbuf *p) { ++p->ref; }

uint8_t pbuf_free(struct pbuf *p)
{
    uint8_t count = 0;
    while (p && !--p->ref) {
        struct pbuf *next = p->next;
        if (p->flags & CUSTOM)
            ((struct rx_buffer *)p)->release(p);
        else if (p->type == PBUF_REF)
            rtos_free(p);
        else
            frame_free(p);
        ++count;
        p = next;
    }
    return count;
}

uint8_t pbuf_header(struct pbuf *p, int16_t change)
{
    if (change < -p->len || change > UINT16_MAX - p->tot_len ||
        (change > 0 && (p->type == PBUF_REF || p->payload - (uint8_t *)(p + 1) < change)))
        return 1;
    p->payload -= change;
    p->len += change;
    p->tot_len += change;
    return 0;
}

void pbuf_cat(struct pbuf *head, struct pbuf *tail)
{
    for (;;) {
        head->tot_len += tail->tot_len;
        if (!head->next)
            break;
        head = head->next;
    }
    head->next = tail;
}

uint16_t pbuf_copy_partial(const struct pbuf *p, void *dst, uint16_t len, uint16_t offset)
{
    unsigned copied = 0;
    for (; p && copied < len; p = p->next) {
        if (offset >= p->len) {
            offset -= p->len;
            continue;
        }
        unsigned n = p->len - offset;
        if (n > len - copied)
            n = len - copied;
        memcpy((uint8_t *)dst + copied, p->payload + offset, n);
        copied += n;
        offset = 0;
    }
    return copied;
}

struct netif;
typedef int8_t err_t;
typedef err_t (*init_fn)(struct netif *);
typedef err_t (*input_fn)(struct pbuf *, struct netif *);
typedef err_t (*output_fn)(struct netif *, struct pbuf *, const uint32_t *);
typedef err_t (*linkoutput_fn)(struct netif *, struct pbuf *);
struct netif {
    struct netif *next;
    uint32_t ip, mask, gateway;
    input_fn input;
    output_fn output;
    linkoutput_fn linkoutput;
    void *status;
    void *state;
    void *client;
    uint16_t mtu;
    uint8_t hwaddr[6], hwaddr_len, flags;
    char name[2];
    uint8_t num;
};
_Static_assert(offsetof(struct netif, ip) == 4 && offsetof(struct netif, input) == 16 &&
               offsetof(struct netif, output) == 20 && offsetof(struct netif, linkoutput) == 24 &&
               offsetof(struct netif, status) == 28 && offsetof(struct netif, state) == 32 &&
               offsetof(struct netif, mtu) == 40 && offsetof(struct netif, hwaddr) == 42 &&
               offsetof(struct netif, hwaddr_len) == 48 && offsetof(struct netif, flags) == 49 &&
               offsetof(struct netif, name) == 50 && offsetof(struct netif, num) == 52 &&
               sizeof(struct netif) == 56, "interface ABI");

enum { UP = 1, LINK_UP = 4, ERR_IF = -12, ERR_MEM = -1 };
static struct netif *interfaces;

void netif_set_addr(struct netif *n, const uint32_t *ip, const uint32_t *mask, const uint32_t *gw)
{
    n->ip = ip ? *ip : 0;
    n->mask = mask ? *mask : 0;
    n->gateway = gw ? *gw : 0;
}

err_t netifapi_netif_add(struct netif *n, const uint32_t *ip, const uint32_t *mask,
                       const uint32_t *gw, void *state, init_fn init, input_fn input)
{
    n->state = state;
    n->input = input;
    netif_set_addr(n, ip, mask, gw);
    if (init(n))
        return ERR_IF;
    for (struct netif *i = interfaces; i; i = i->next)
        if (i == n)
            return 0;
    n->num = interfaces ? interfaces->num + 1 : 0;
    n->next = interfaces;
    interfaces = n;
    return 0;
}

struct netif *netif_find(const char *name)
{
    for (struct netif *n = interfaces; n; n = n->next)
        if (!memcmp(name, n->name, 2) && name[2] == '0' + n->num)
            return n;
    return NULL;
}

err_t netifapi_netif_common(struct netif *n, void (*action)(struct netif *), init_fn check)
{
    if (check)
        return check(n);
    action(n);
    return 0;
}

void netif_set_up(struct netif *n) { n->flags |= UP; }
void netif_set_down(struct netif *n) { n->flags &= ~UP; }
void netif_set_link_up(struct netif *n) { n->flags |= LINK_UP; }
void netif_set_link_down(struct netif *n) { n->flags &= ~LINK_UP; }

/* The vendor manager references IP services even with DHCP disabled.
 * No routes, leases or DNS configuration are owned by the radio. */
void netif_set_default(struct netif *n) {}
err_t etharp_output(struct netif *n, struct pbuf *p, const uint32_t *address) { return ERR_IF; }
err_t dhcp_start(struct netif *n) { return ERR_IF; }
void dhcp_stop(struct netif *n) {}
err_t dhcp_release(struct netif *n) { return ERR_IF; }
uint8_t dhcp_supplied_address(const struct netif *n) { return 0; }
int __wrap_net_quick_dhcp_restore(void) { return ERR_IF; }
void __wrap_net_quick_dhcp_stop(struct netif *n) { n->flags &= ~(LINK_UP | UP); }
void dns_setserver(uint8_t i, const uint32_t *address) {}
const uint32_t *dns_getserver(uint8_t i) { static const uint32_t none; return &none; }

struct radio_interface {
    struct netif netif;
    uint8_t unused[32];
    void *mac;
    uint8_t station, admission, unused1, isolated;
};
_Static_assert(offsetof(struct radio_interface, mac) == 88 &&
               offsetof(struct radio_interface, isolated) == 95, "radio interface ABI");

/* What the radio notes about a frame, 76 bytes into its buffer. The parts of an
 * aggregate have their own buffers, and only the first one has the notes. */
enum { AGGREGATE = 1, FOUR_ADDRESS = 4 };
struct received_frame {
    struct rx_buffer buffer;
    uint8_t unused[56];
    uint32_t notes;
    struct received_frame *parts[7];
};
_Static_assert(offsetof(struct received_frame, notes) == 76 &&
               offsetof(struct received_frame, parts) == 80, "RX notes ABI");

static uint32_t frame_notes(const struct received_frame *frame)
{
    static struct received_frame *const *next, *const *end;
    static uint32_t notes;
    if (next)
        ++next;
    else {
        notes = frame->notes;
        next = notes & AGGREGATE ? frame->parts : NULL;
        end = frame->parts + 7;
    }
    if (next == end || (next && !*next))
        next = NULL;
    return notes;
}

typedef bool (*frame_receiver)(const uint8_t *, const struct pbuf *, uint16_t, uint8_t station, bool four_address);
static frame_receiver receive_frame;
extern struct pbuf *net_buf_tx_alloc(uint16_t length);
extern void bl618_eapol(struct netif *, const void *, unsigned);

void bl618_set_frame_receiver(frame_receiver receiver) { receive_frame = receiver; }

err_t tcpip_input(struct pbuf *frame, struct netif *iface)
{
    const uint32_t notes = frame_notes((struct received_frame *)frame);
    const bool bridged = notes & FOUR_ADDRESS;
    if (frame->len >= 14 && frame->payload[12] == 0x88 && frame->payload[13] == 0x8e)
        bl618_eapol(iface, frame->payload, frame->len);
    /* The radio forwards between its clients until one of them bridges. */
    else if (receive_frame && receive_frame(iface->hwaddr, frame, frame->tot_len, notes >> 16, bridged) && bridged)
        ((struct radio_interface *)iface)->isolated = 1;
    pbuf_free(frame);
    return 0;
}
static struct netif *find_interface(const uint8_t address[6])
{
    struct netif *iface;
    for (iface = interfaces; iface; iface = iface->next) {
        if ((iface->flags & UP) && iface->linkoutput &&
            memcmp(iface->hwaddr, address, 6) == 0)
            break;
    }
    return iface;
}

enum { STATIONS = 6 };
extern const uint8_t sta_info_tab[STATIONS][560];
extern uint8_t sta_idx_get_valid(uint8_t), sta_idx_get_inst_nbr(uint8_t), mac_vif_get_index(const void *);
extern const uint8_t *sta_idx_getp_mac_addr(uint8_t);

const uint8_t *bl618_client(const uint8_t address[6], uint8_t station)
{
    const struct netif *iface = find_interface(address);
    return iface && station < STATIONS && sta_idx_get_valid(station) &&
        sta_idx_get_inst_nbr(station) == mac_vif_get_index(((const struct radio_interface *)iface)->mac)
        ? sta_idx_getp_mac_addr(station) : NULL;
}

/* The radio picks the station by the frame's destination, which may be a device
 * behind it. A four-address frame goes out addressed to its receiver, and gets its
 * destination back once the station is chosen. */
static struct {
    const struct pbuf *frame;
    uint8_t destination[6];
} four_address;
extern void __real_tx_desc_init_for_fhost(uint8_t *descriptor, unsigned length, int parts, void *data, void *lengths,
                                          unsigned vif, unsigned station, unsigned tid, unsigned flags, int raw);

void __wrap_tx_desc_init_for_fhost(uint8_t *descriptor, unsigned length, int parts, void *data, void *lengths,
                                   unsigned vif, unsigned station, unsigned tid, unsigned flags, int raw)
{
    enum { DESTINATION = 34, USE_FOUR_ADDRESS = 256 };
    const uint8_t *frame = (const uint8_t *)four_address.frame;
    const bool ours = frame && descriptor > frame && descriptor < frame + FRAME_SIZE;
    __real_tx_desc_init_for_fhost(descriptor, length, parts, data, lengths, vif, station, tid,
                                  ours ? flags | USE_FOUR_ADDRESS : flags, raw);
    if (ours)
        memcpy(descriptor + DESTINATION, four_address.destination, 6);
}

/* With a receiver, sends a four-address frame to that station. */
int bl618_send_ethernet(const uint8_t address[6], const void *data, uint16_t length, const uint8_t *receiver)
{
    struct netif *iface = find_interface(address);
    if (!iface || length < 14)
        return ERR_IF;

    /* The blob's allocator reserves its transmit descriptor headroom. */
    struct pbuf *frame = net_buf_tx_alloc(length);
    if (!frame)
        return ERR_MEM;
    memcpy(frame->payload, data, length);
    if (receiver) {
        memcpy(four_address.destination, data, 6);
        memcpy(frame->payload, receiver, 6);
        four_address.frame = frame;
    }
    int result = iface->linkoutput(iface, frame);
    four_address.frame = NULL;

    pbuf_free(frame);
    return result;
}

/* The radio passes on and forwards data from a client that has not logged in. Until
 * then, take only login frames meant for us. */
extern int __real_rxu_cntrl_frame_handle(void *frame);

static bool is_login(const uint8_t *header, unsigned size)
{
    static const uint8_t eapol[] = { 0xaa, 0xaa, 3, 0, 0, 0, 0x88, 0x8e };
    enum { QOS = 0x80, TO_DS = 1, FROM_DS = 2, PROTECTED = 0x40, HT_CONTROL = 0x80, AGGREGATE = 0x80 };
    unsigned length = 24;
    if ((header[1] & (TO_DS | FROM_DS)) == (TO_DS | FROM_DS))
        length += 6;
    const unsigned qos = length;
    if (header[0] & QOS)
        length += header[1] & HT_CONTROL ? 6 : 2;
    if (header[1] & PROTECTED)
        length += 8;
    return size >= length + sizeof(eapol) && !memcmp(header + length, eapol, sizeof(eapol)) &&
        !(header[1] & TO_DS && memcmp(header + 4, header + 16, 6)) &&
        !(header[0] & QOS && header[qos] & AGGREGATE);
}

int __wrap_rxu_cntrl_frame_handle(void *frame)
{
    enum { DATA_BUFFER = 28, LENGTH = 48, STATUS = 84, KNOWN_STATION = 1 << 25, PORT = 52, PORT_OPEN = 2,
           TYPE = 0x0c, DATA = 0x08 };
    const uint8_t *descriptor = frame;
    const uint32_t status = *(const uint32_t *)(descriptor + STATUS);
    if (status & KNOWN_STATION) {
        const uint8_t *header = (*(const uint8_t *const *const *)(descriptor + DATA_BUFFER))[2];
        const unsigned size = *(const uint16_t *)(descriptor + LENGTH);
        const unsigned station = (status >> 15 & 0x3ff) - 8;
        if (size < 2 || ((header[0] & TYPE) == DATA && (station >= STATIONS ||
            (sta_info_tab[station][PORT] != PORT_OPEN && !is_login(header, size)))))
            return 0;
    }
    return __real_rxu_cntrl_frame_handle(frame);
}

/* The radio neither sends nor confirms a frame from a station that has left its
 * network, and the key exchange waits for that confirmation without a timeout. */
typedef void (*sent_fn)(struct pbuf *frame, unsigned status, void *context);
extern uint8_t mac_vif_get_type(const void *mac), mac_vif_get_active(const void *mac);
extern int __real_fhost_tx_start(struct radio_interface *, struct pbuf *, sent_fn, void *);
extern struct {
    uint8_t unused[1592];
    void *lock;
} fhost_tx_env;
extern void rtos_mutex_lock(void *), rtos_mutex_unlock(void *);

int __wrap_fhost_tx_start(struct radio_interface *iface, struct pbuf *frame, sent_fn sent, void *context)
{
    enum { STATION = 0 };
    /* The driver waits for this lock before it picks a queue, and the station can
     * leave meanwhile. Once it is free, no other fibre runs until the driver has it. */
    rtos_mutex_lock(fhost_tx_env.lock);
    rtos_mutex_unlock(fhost_tx_env.lock);
    if (mac_vif_get_type(iface->mac) != STATION || mac_vif_get_active(iface->mac))
        return __real_fhost_tx_start(iface, frame, sent, context);
    if (sent)
        sent(frame, 0, context);
    pbuf_free(frame);
    return 0;
}

/* Retain only diagnostic codes. The SDK structure also contains the passphrase. */
int bl618_sta_failure(uint16_t *status, uint16_t *reason)
{
    wifi_mgmr_connect_ind_stat_info_t info;
    int result = wifi_mgmr_sta_connect_ind_stat_get(&info);
    if (result == 0) {
        *status = info.status_code;
        *reason = info.reason_code;
    }
    return result;
}
