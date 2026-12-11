#include <stddef.h>
#include <stdint.h>
#include <string.h>

#include "include/wifi_mgmr_ext.h"
#include <lwip/api.h>
#include <lwip/memp.h>
#include <lwip/netif.h>
#include <lwip/pbuf.h>
#include <lwip/tcpip.h>

/* The prebuilt libwifi6 net adapter accesses these fields directly. */
_Static_assert(offsetof(struct netconn, recvmbox) == 16, "supplicant mailbox ABI (-fshort-enums)");
_Static_assert(offsetof(struct netconn, callback) == 44, "supplicant receive callback ABI");
_Static_assert(MEMP_NETBUF == 6, "vendor netbuf pool ABI");
_Static_assert(offsetof(struct netif, input) == 16, "netif input ABI");
_Static_assert(offsetof(struct netif, linkoutput) == 24, "netif linkoutput ABI");
_Static_assert(offsetof(struct netif, hwaddr) == 42, "netif hardware address ABI");
_Static_assert(offsetof(struct netif, name) == 50, "netif name ABI");
_Static_assert(offsetof(struct pbuf, tot_len) == 8, "pbuf length ABI");

typedef void (*frame_receiver)(const uint8_t *address, const struct pbuf *frame, uint16_t length);

static frame_receiver receive_frame;

extern struct pbuf *net_buf_tx_alloc(uint16_t length);
extern err_t __real_tcpip_input(struct pbuf *frame, struct netif *iface);

void bl618_set_frame_receiver(frame_receiver receiver)
{
    receive_frame = receiver;
}

static int is_radio_interface(const struct netif *iface)
{
    return iface->name[0] == 'w' && iface->name[1] == 'l' && iface->hwaddr_len == 6;
}

/* The SDK feeds authentication frames to the supplicant's L2 socket on
 * the TCP/IP thread. The socket takes ownership when the hook succeeds. */
extern err_t net_eth_receive(struct pbuf *frame, struct netif *iface);

static err_t supplicant_input(struct pbuf *frame, struct netif *iface)
{
    if (net_eth_receive(frame, iface) != ERR_OK)
        pbuf_free(frame);
    return ERR_OK;
}

err_t __wrap_tcpip_input(struct pbuf *frame, struct netif *iface)
{
    if (!receive_frame || !is_radio_interface(iface))
        return __real_tcpip_input(frame, iface);

    if (frame->len >= 14) {
        const uint8_t *ethernet = frame->payload;
        if (ethernet[12] == 0x88 && ethernet[13] == 0x8e)
            return tcpip_inpkt(frame, iface, supplicant_input);
    }
    receive_frame(iface->hwaddr, frame, frame->tot_len);
    pbuf_free(frame);
    return ERR_OK;
}

int bl618_send_ethernet(const uint8_t address[6], const void *data, uint16_t length)
{
    struct netif *iface;
    NETIF_FOREACH(iface) {
        if (is_radio_interface(iface) && netif_is_up(iface) && iface->linkoutput &&
            memcmp(iface->hwaddr, address, 6) == 0)
            break;
    }
    if (!iface || length < 14)
        return ERR_IF;

    /* The blob's allocator reserves its transmit descriptor headroom. */
    struct pbuf *frame = net_buf_tx_alloc(length);
    if (!frame)
        return ERR_MEM;
    err_t result = pbuf_take(frame, data, length);
    if (result == ERR_OK)
        result = iface->linkoutput(iface, frame);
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
