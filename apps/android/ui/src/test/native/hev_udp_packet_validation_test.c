/* Exercise the production SOCKS UDP parser with real datagram sockets.
 * Cooperative scheduler and object dispatch are test adapters only. */
#define _GNU_SOURCE
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>
#include <hev-task.h>
#include <hev-task-io.h>
#include "hev-socks5-udp.h"
#undef HEV_SOCKS5_UDP_TYPE
#define HEV_SOCKS5_UDP_TYPE NULL
#include <hev-task-io-socket.h>
#include "hev-socks5.h"
#include "hev-socks5-misc-priv.h"
#include "hev-socks5-logger-priv.h"
static int task_io_yielder (HevTaskYieldType type, void *data) { return -1; }
#include "udp-parser-under-test.inc"

int hev_task_io_socket_recvmmsg (int fd, void *m, unsigned int n,
                                int flags, HevTaskIOYielder y, void *d) {
    return recvmmsg (fd, m, n, flags, NULL);
}
int hev_socks5_task_io_yielder (HevTaskYieldType type, void *data) { return -1; }
void hev_socks5_set_timeout (HevSocks5 *self, int value) { self->timeout = value; }
int hev_socks5_addr_len (const HevSocks5Addr *a) {
    switch (a->atype) {
    case HEV_SOCKS5_ADDR_TYPE_IPV4: return 7;
    case HEV_SOCKS5_ADDR_TYPE_IPV6: return 19;
    case HEV_SOCKS5_ADDR_TYPE_NAME: return 4 + a->domain.len;
    default: return -1;
    }
}
static int test_fd (HevSocks5UDP *s) { return HEV_SOCKS5 (s)->fd; }
int hev_socks5_udp_get_fd (HevSocks5UDP *s) { return test_fd (s); }
void hev_socks5_logger_log (HevSocks5LoggerLevel level, const char *fmt, ...) {}
static HevSocks5UDPIface test_iface = { .get_fd = test_fd };
static void *iface (HevObject *o, void *type) { return &test_iface; }

static void check (const unsigned char *packet, size_t length, int valid,
                   size_t capacity) {
    int pair[2];
    assert (!socketpair (AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK, 0, pair));
    HevSocks5 self = { .fd = pair[1], .type = HEV_SOCKS5_TYPE_UDP_IN_UDP,
                      .udp_associated = 1 };
    HevObjectClass klass = { .iface = iface };
    HEV_OBJECT (&self)->klass = &klass;
    unsigned char *buffer = calloc (1, capacity);
    HevSocks5UDPMsg msg = { .buf = buffer, .len = capacity };
    assert (send (pair[0], packet, length, 0) == (ssize_t)length);
    int result = hev_socks5_udp_recvmmsg_udp (&self, &msg, 1, 1);
    if (valid) {
        assert (result == 1 && msg.addr && msg.len == 1);
        assert (*(unsigned char *)msg.buf == 42);
    } else {
        assert (result == -1 && errno == EAGAIN);
    }
    free (buffer); close (pair[0]); close (pair[1]);
}
static void mixed_batch (void) {
    int pair[2];
    assert (!socketpair (AF_UNIX, SOCK_DGRAM | SOCK_NONBLOCK, 0, pair));
    HevSocks5 self = { .fd = pair[1], .type = HEV_SOCKS5_TYPE_UDP_IN_UDP,
                      .udp_associated = 1 };
    const unsigned char valid[] = {0,0,0,1,127,0,0,1,0,53,42};
    const unsigned char invalid[] = {0,0,0};
    char buffers[4][64];
    HevSocks5UDPMsg messages[4];
    for (int i = 0; i < 4; i++) {
        messages[i].buf = buffers[i]; messages[i].len = sizeof buffers[i];
        const unsigned char *p = (i & 1) ? valid : invalid;
        size_t n = (i & 1) ? sizeof valid : sizeof invalid;
        assert (send (pair[0], p, n, 0) == (ssize_t)n);
    }
    int count = hev_socks5_udp_recvmmsg_udp (&self, messages, 4, 1);
    assert (count == 2);
    for (int i = 0; i < count; i++) {
        assert (messages[i].addr && messages[i].len == 1);
        assert (*(unsigned char *)messages[i].buf == 42);
    }
    close (pair[0]); close (pair[1]);
}
int main (void) {
    const unsigned char ipv4[] = {0,0,0,1,127,0,0,1,0,53,42};
    const unsigned char ipv6[] = {0,0,0,4,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,0,53,42};
    const unsigned char domain[] = {0,0,0,3,1,'a',0,53,42};
    unsigned char invalid[sizeof ipv4];
    for (int i = 0; i < 10; i++) check (ipv4, i, 0, 64);
    check (ipv4, sizeof ipv4, 1, 64);
    check (ipv6, sizeof ipv6, 1, 64);
    check (domain, sizeof domain, 1, 64);
    check (domain, 4, 0, 4); /* domain length is not present */
    check (ipv4, sizeof ipv4, 0, 10); /* MSG_TRUNC must not become payload */
    memcpy (invalid, ipv4, sizeof invalid); invalid[2] = 1;
    check (invalid, sizeof invalid, 0, 64); /* RFC1928 fragments unsupported */
    memcpy (invalid, ipv4, sizeof invalid); invalid[0] = 1;
    check (invalid, sizeof invalid, 0, 64);
    memcpy (invalid, ipv4, sizeof invalid); invalid[3] = 99;
    check (invalid, sizeof invalid, 0, 64);
    mixed_batch ();
    puts ("PASS SOCKS UDP short/malformed/truncated packets dropped; IPv4/IPv6/domain preserved");
}
