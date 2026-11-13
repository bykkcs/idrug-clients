#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <unistd.h>
static int calls;
static ssize_t test_write(int fd, const void *data, size_t size) {
    assert(fd==42 && size==1);
    if (++calls==1) { errno=EINTR; return -1; }
    return 1;
}
#define write test_write
#include "hev-socks5-tunnel.c"
#undef write
struct tcp_pcb *tcp_active_pcbs;
void tcp_fasttmr(void) {}
void tcp_slowtmr(void) {}
void ip_reass_tmr(void) {}
void ip6_reass_tmr(void) {}
void nd6_tmr(void) {}
void hev_logger_log(HevLoggerLevel level, const char *format, ...) {}
int main(void) {
    event_fds[1]=42;
    atomic_store(&tsync,SYNC_SEND);
    hev_socks5_tunnel_stop();
    assert(calls==2);
    assert((atomic_load(&tsync)&SYNC_SENT)!=0);
    assert((atomic_load(&tsync)&SYNC_WAIT)==0);
    hev_socks5_tunnel_stop();
    assert(calls==2);
    puts("PASS interrupted stop write retries; sent stop remains idempotent");
}
