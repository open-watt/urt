/* libwifi6 uses BSD socket names for local IPC between cooperative radio
 * tasks. Only the control port and per-interface EAPOL queues exist here.
 * No datagram is sent to the network or parsed as IP. */
#include <stddef.h>
#include <stdint.h>
#include <string.h>

extern int bl618_wait(int timeout, int (*ready)(void *), void *context);
extern void *rtos_malloc(unsigned);
extern void rtos_free(void *);

struct address {
    uint8_t size, family;
    uint16_t port;
    uint32_t ip;
    uint8_t pad[8];
};
struct vector { const void *data; unsigned size; };
struct message {
    struct address *address;
    unsigned length;
    struct vector *parts;
    unsigned count;
};
/* The archive also passes msghdr's control and flags words, which local IPC leaves unused. */
_Static_assert(offsetof(struct address, port) == 2 && offsetof(struct address, ip) == 4 &&
               sizeof(struct address) == 16, "sockaddr_in ABI");
_Static_assert(offsetof(struct vector, size) == 4 && sizeof(struct vector) == 8, "iovec ABI");
_Static_assert(offsetof(struct message, length) == 4 && offsetof(struct message, parts) == 8 &&
               offsetof(struct message, count) == 12, "msghdr ABI");
struct datagram {
    struct datagram *next;
    uint16_t source, length;
    uint8_t data[];
};
struct endpoint {
    struct datagram *head, *tail;
    struct netif *iface;
    uint16_t port, peer;
    unsigned depth;
};

/* The blob uses 32-bit descriptor masks. Reserve descriptor zero. */
static struct endpoint endpoints[16];
static uint32_t readable;

uint16_t lwip_htons(uint16_t n) { return __builtin_bswap16(n); }
uint32_t lwip_htonl(uint32_t n) { return __builtin_bswap32(n); }

static struct endpoint *lookup(unsigned fd)
{
    return fd < 16 && endpoints[fd].port ? &endpoints[fd] : NULL;
}

static int find_port(uint16_t port)
{
    for (int i = 1; i < 16; ++i)
        if (endpoints[i].port == port)
            return i;
    return -1;
}

int lwip_socket(int family, int type, int protocol)
{
    if (family != 2 || type != 2)
        return -1;
    int fd = find_port(0);
    if (fd > 0)
        endpoints[fd].port = lwip_htons(65535 - fd);
    return fd;
}

static void pop(int fd)
{
    struct endpoint *e = &endpoints[fd];
    struct datagram *d = e->head;
    e->head = d->next;
    if (!--e->depth) {
        e->tail = NULL;
        readable &= ~(1u << fd);
    }
    rtos_free(d);
}

int lwip_close(int fd)
{
    struct endpoint *e = lookup(fd);
    if (!e)
        return -1;
    while (e->head)
        pop(fd);
    *e = (struct endpoint){0};
    return 0;
}

int lwip_bind(int fd, const struct address *addr, unsigned size)
{
    struct endpoint *e = lookup(fd);
    if (!e || size != sizeof(*addr))
        return -1;
    if (addr->port) {
        if (lwip_htons(addr->port) >= 65520 || find_port(addr->port) >= 0)
            return -1;
        e->port = addr->port;
    }
    return 0;
}

int lwip_connect(int fd, const struct address *addr, unsigned size)
{
    struct endpoint *e = lookup(fd);
    if (!e || size != sizeof(*addr) || addr->ip != lwip_htonl(0x7f000001))
        return -1;
    e->peer = addr->port;
    return 0;
}

static int enqueue(int fd, uint16_t source, const struct vector *parts, unsigned count)
{
    struct endpoint *e = lookup(fd);
    if (!e || e->depth >= 16)
        return -1;
    unsigned length = 0;
    for (unsigned i = 0; i < count; ++i) {
        if (parts[i].size > UINT16_MAX - length)
            return -1;
        length += parts[i].size;
    }
    struct datagram *d = rtos_malloc(sizeof(*d) + length);
    if (!d)
        return -1;
    *d = (struct datagram){ .source = source, .length = length };
    uint8_t *dst = d->data;
    for (unsigned i = 0; i < count; ++i) {
        memcpy(dst, parts[i].data, parts[i].size);
        dst += parts[i].size;
    }
    if (e->tail)
        e->tail->next = d;
    else
        e->head = d;
    e->tail = d;
    ++e->depth;
    readable |= 1u << fd;
    return length;
}

int lwip_sendmsg(int fd, const struct message *msg, int flags)
{
    struct endpoint *e = lookup(fd);
    if (!e)
        return -1;
    uint16_t port = msg->address ? msg->address->port : e->peer;
    return port ? enqueue(find_port(port), e->port, msg->parts, msg->count) : -1;
}

int lwip_sendto(int fd, const void *data, unsigned size, int flags, struct address *addr, unsigned len)
{
    struct vector part = { data, size };
    struct message msg = { addr, len, &part, 1 };
    return lwip_sendmsg(fd, &msg, flags);
}

int lwip_send(int fd, const void *data, unsigned size, int flags)
{
    return lwip_sendto(fd, data, size, flags, NULL, 0);
}

static int ready(void *mask) { return (readable & *(uint32_t *)mask) != 0; }

/* RV32 SDK timeval has a 64-bit seconds field and 32-bit microseconds. */
struct timeout { int64_t seconds; int32_t micros; };
_Static_assert(offsetof(struct timeout, micros) == 8 && sizeof(struct timeout) == 16, "timeval ABI");

int lwip_select(int n, uint32_t *reads, uint32_t *writes, uint32_t *errors, const struct timeout *tv)
{
    if (n < 0 || n > 16)
        return -1;
    uint32_t mask = reads ? *reads & ((1u << n) - 1) : 0;
    int ms = -1;
    if (tv) {
        int64_t duration = tv->seconds * 1000 + (tv->micros + 999) / 1000;
        ms = duration > INT32_MAX ? INT32_MAX : (int)duration;
    }
    bl618_wait(ms, ready, &mask);
    if (writes) *writes = 0;
    if (errors) *errors = 0;
    if (reads) *reads = mask & readable;
    return __builtin_popcount(mask & readable);
}

int lwip_recvfrom(int fd, void *data, unsigned size, int flags, struct address *addr, unsigned *len)
{
    struct endpoint *e = lookup(fd);
    if (!e)
        return -1;
    uint32_t mask = 1u << fd;
    if (!bl618_wait(flags & 8 ? 0 : -1, ready, &mask))
        return -1;
    struct datagram *d = e->head;
    if (addr && len && *len >= sizeof(*addr)) {
        *len = sizeof(*addr);
        *addr = (struct address){ sizeof(*addr), 2, d->source, lwip_htonl(0x7f000001) };
    }
    if (size > d->length)
        size = d->length;
    memcpy(data, d->data, size);
    if (!(flags & 1))  /* MSG_PEEK */
        pop(fd);
    return size;
}

int lwip_recv(int fd, void *data, unsigned size, int flags)
{
    return lwip_recvfrom(fd, data, size, flags, NULL, NULL);
}

/* Bypass net_al's private netconn mailbox. net_l2_send still uses the
 * radio's normal TX completion semaphore. */
int __wrap_net_l2_socket_create(struct netif *iface, uint16_t protocol)
{
    if (protocol != 0x888e)
        return -1;
    int fd = lwip_socket(2, 2, 0);
    if (fd > 0)
        endpoints[fd].iface = iface;
    return fd;
}

int __wrap_net_l2_socket_delete(int fd) { return lwip_close(fd); }

void bl618_eapol(struct netif *iface, const void *data, unsigned size)
{
    struct vector part = { data, size };
    for (int i = 1; i < 16; ++i)
        if (endpoints[i].iface == iface)
            enqueue(i, 0, &part, 1);
}
