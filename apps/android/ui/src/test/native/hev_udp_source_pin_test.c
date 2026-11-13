/* Real UDP ASSOCIATE source preparation with real IPv4-mapped/IPv6 sockets.
 * Only the cooperative scheduler/socket registration is stubbed. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <arpa/inet.h>
#include "hev-socks5-client-udp.c"

void *hev_calloc (size_t count, size_t size) { return calloc (count, size); }
void *hev_malloc (size_t size) { return malloc (size); }
void *hev_malloc0 (size_t size) { return calloc (1, size); }
void hev_free (void *ptr) { free (ptr); }
HevSocks5AddrFamily hev_socks5_get_addr_family (HevSocks5 *self) { return self->addr_family; }
int hev_socks5_socket (int type) {
    int fd = socket (AF_INET6, type, 0), zero = 0;
    if (fd >= 0) setsockopt (fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof (zero));
    return fd;
}
static int binder (HevSocks5 *self, int fd, const struct sockaddr *addr) { return 0; }

/* Keep the real address conversion; unused scheduler routines are discarded. */
#define hev_socks5_socket unused_scheduler_socket
#include "hev-socks5-misc.c"
#undef hev_socks5_socket

static void verify (const char *ip, int ipv4)
{
    struct sockaddr_in6 address = { .sin6_family = AF_INET6 };
    socklen_t length = sizeof (address);
    int listener = hev_socks5_socket (SOCK_STREAM);
    assert (listener >= 0);
    assert (!bind (listener, (struct sockaddr *)&address, sizeof (address)));
    assert (!getsockname (listener, (struct sockaddr *)&address, &length));
    assert (!listen (listener, 1));
    assert (inet_pton (AF_INET6, ip, &address.sin6_addr) == 1);
    int tcp = hev_socks5_socket (SOCK_STREAM);
    assert (!connect (tcp, (struct sockaddr *)&address, sizeof (address)));
    int accepted = accept (listener, NULL, NULL);
    assert (accepted >= 0);

    HevSocks5ClientUDP self = {0};
    HevSocks5Class klass = {0};
    klass.binder = binder;
    HEV_OBJECT (&self)->klass = (HevObjectClass *)&klass;
    HEV_SOCKS5 (&self)->fd = tcp;
    HEV_SOCKS5 (&self)->type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    self.fd = -1;
    HevSocks5Addr *announced = hev_socks5_client_udp_get_upstream_addr (HEV_SOCKS5_CLIENT (&self));
    assert (announced && self.fd >= 0);
    length = sizeof (address);
    assert (!getsockname (self.fd, (struct sockaddr *)&address, &length));
    assert (address.sin6_port != 0);
    assert (announced->atype == (ipv4 ? HEV_SOCKS5_ADDR_TYPE_IPV4 : HEV_SOCKS5_ADDR_TYPE_IPV6));
    assert ((ipv4 ? announced->ipv4.port : announced->ipv6.port) == address.sin6_port);
    int attacker = hev_socks5_socket (SOCK_DGRAM);
    assert (bind (attacker, (struct sockaddr *)&address, sizeof (address)) < 0);
    close (attacker); close (self.fd); close (tcp); close (accepted); close (listener);
    free (announced);
}

int main (void) {
    verify ("::ffff:127.0.0.1", 1);
    verify ("::1", 0);
    puts ("PASS authenticated UDP source is bound and non-wildcard before ASSOCIATE (IPv4 and IPv6)");
    return 0;
}
