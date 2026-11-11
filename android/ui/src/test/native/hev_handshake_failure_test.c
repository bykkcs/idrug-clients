/* Real request writer: inject only address allocation and send failure. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "hev-socks5-client.c"
static int mode, outstanding, sends;
void hev_socks5_logger_log(HevSocks5LoggerLevel level, const char *fmt, ...) {}
int hev_socks5_task_io_yielder(HevTaskYieldType type, void *data) { return 0; }
void hev_free(void *p) { if (p) { outstanding--; free(p); } }
ssize_t hev_task_io_socket_sendmsg(int fd, const struct msghdr *msg, int flags,
                                  HevTaskIOYielder yielder, void *data) {
    sends++;
    return mode == 2 ? -1 : msg->msg_iov[0].iov_len + msg->msg_iov[1].iov_len;
}
static HevSocks5Addr *address(HevSocks5Client *self) {
    if (mode == 0) return NULL;
    HevSocks5Addr *a = calloc(1, sizeof(*a));
    assert(a); outstanding++;
    a->atype = mode == 1 ? 99 : HEV_SOCKS5_ADDR_TYPE_IPV4;
    return a;
}
int main(int argc, char **argv) {
    mode = argc > 1 ? atoi(argv[1]) : 0;
    HevSocks5Client self = {0};
    HevSocks5ClientClass klass = {0};
    klass.get_upstream_addr = address;
    HEV_OBJECT(&self)->klass = (HevObjectClass *)&klass;
    HEV_SOCKS5(&self)->type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    for (int i = 0; i < 1000; i++) {
        assert(hev_socks5_client_write_request(&self) == (mode == 3 ? 0 : -1));
        assert(outstanding == 0);
    }
    assert(sends == (mode < 2 ? 0 : 1000));
    printf("PASS handshake failure mode=%d: no crash, no allocation retained\n", mode);
    return 0;
}
