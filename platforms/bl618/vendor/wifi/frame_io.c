#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "include/wifi_mgmr_ext.h"

/* Only the ABI used by libwifi6's net_al.o. RX descriptors belong to the
 * radio. TX descriptors live in the headroom requested by net_buf_tx_alloc. */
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
_Static_assert(offsetof(struct rx_buffer, release) == 16, "RX callback ABI");

struct pbuf *pbuf_alloced_custom(unsigned layer, uint16_t length, unsigned type,
                                struct pbuf *packet, void *payload, uint16_t capacity)
{
    *packet = (struct pbuf){ .payload = payload, .tot_len = length, .len = length,
                            .type = type, .flags = CUSTOM, .ref = 1 };
    return packet;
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
    struct pbuf *p = rtos_malloc(sizeof(*p) + headroom + length);
    if (p)
        *p = (struct pbuf){ .payload = (uint8_t *)(p + 1) + headroom,
                           .tot_len = length, .len = length, .type = type, .ref = 1 };
    return p;
}

void pbuf_ref(struct pbuf *p) { ++p->ref; }

unsigned pbuf_free(struct pbuf *p)
{
    unsigned count = 0;
    while (p && !--p->ref) {
        struct pbuf *next = p->next;
        if (p->flags & CUSTOM)
            ((struct rx_buffer *)p)->release(p);
        else
            rtos_free(p);
        ++count;
        p = next;
    }
    return count;
}

int pbuf_header(struct pbuf *p, int16_t change)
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

uint16_t pbuf_copy_partial(const struct pbuf *p, uint8_t *dst, uint16_t len, uint16_t offset)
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
        memcpy(dst + copied, p->payload + offset, n);
        copied += n;
        offset = 0;
    }
    return copied;
}

struct netif;
typedef int (*input_fn)(struct pbuf *, struct netif *);
typedef int (*output_fn)(struct netif *, struct pbuf *);
struct netif {
    struct netif *next;
    uint32_t ip, mask, gateway;
    input_fn input;
    void *output;
    output_fn linkoutput;
    void *status;
    void *state;
    void *client;
    uint16_t mtu;
    uint8_t hwaddr[6], hwaddr_len, flags;
    char name[2];
    uint8_t num;
};
_Static_assert(offsetof(struct netif, state) == 32, "VIF ABI");
_Static_assert(offsetof(struct netif, hwaddr) == 42, "MAC ABI");
_Static_assert(offsetof(struct netif, num) == 52, "interface number ABI");

enum { UP = 1, LINK_UP = 4, ERR_IF = -12, ERR_MEM = -1 };
static struct netif *interfaces;

void netif_set_addr(struct netif *n, const uint32_t *ip, const uint32_t *mask, const uint32_t *gw)
{
    n->ip = ip ? *ip : 0;
    n->mask = mask ? *mask : 0;
    n->gateway = gw ? *gw : 0;
}

int netifapi_netif_add(struct netif *n, const uint32_t *ip, const uint32_t *mask,
                       const uint32_t *gw, void *state, int (*init)(struct netif *), input_fn input)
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

int netifapi_netif_common(struct netif *n, void (*action)(struct netif *), int (*check)(struct netif *))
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
int etharp_output(void) { return ERR_IF; }
int dhcp_start(struct netif *n) { return ERR_IF; }
void dhcp_stop(struct netif *n) {}
int dhcp_release(struct netif *n) { return ERR_IF; }
int dhcp_supplied_address(struct netif *n) { return 0; }
int __wrap_net_quick_dhcp_restore(void) { return ERR_IF; }
void __wrap_net_quick_dhcp_stop(struct netif *n) { n->flags &= ~(LINK_UP | UP); }
void dns_setserver(unsigned i, const void *address) {}
const uint32_t *dns_getserver(unsigned i) { static const uint32_t none; return &none; }

typedef void (*frame_receiver)(const uint8_t *, const struct pbuf *, uint16_t);
static frame_receiver receive_frame;
extern struct pbuf *net_buf_tx_alloc(uint16_t length);
extern void bl618_eapol(struct netif *, const void *, unsigned);

void bl618_set_frame_receiver(frame_receiver receiver) { receive_frame = receiver; }

int tcpip_input(struct pbuf *frame, struct netif *iface)
{
    if (frame->len >= 14 && frame->payload[12] == 0x88 && frame->payload[13] == 0x8e)
        bl618_eapol(iface, frame->payload, frame->len);
    else if (receive_frame)
        receive_frame(iface->hwaddr, frame, frame->tot_len);
    pbuf_free(frame);
    return 0;
}
int bl618_send_ethernet(const uint8_t address[6], const void *data, uint16_t length)
{
    struct netif *iface;
    for (iface = interfaces; iface; iface = iface->next) {
        if ((iface->flags & UP) && iface->linkoutput &&
            memcmp(iface->hwaddr, address, 6) == 0)
            break;
    }
    if (!iface || length < 14)
        return ERR_IF;

    /* The blob's allocator reserves its transmit descriptor headroom. */
    struct pbuf *frame = net_buf_tx_alloc(length);
    if (!frame)
        return ERR_MEM;
    memcpy(frame->payload, data, length);
    int result = iface->linkoutput(iface, frame);

    pbuf_free(frame);
    return result;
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
