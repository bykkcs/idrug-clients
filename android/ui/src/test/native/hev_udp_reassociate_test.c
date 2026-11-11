/* Actual UDP splice state machine, real EOF sockets, controlled scheduler and
 * SOCKS handshake. The packet-path suite separately exercises real Xray auth. */
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#ifndef IDRUG_UDP_SOURCE
#define IDRUG_UDP_SOURCE "hev-socks5-session-udp.c"
#endif
#include IDRUG_UDP_SOURCE

static HevConfigServer server;
static int reconnects, sent, fail_connect, fail_auth, peer = -1, mutex_depth, detached;

HevTask *hev_task_self (void) { return (HevTask *)1; }
int hev_task_mod_fd (HevTask *task, int fd, unsigned int events) { return 0; }
int hev_task_add_fd (HevTask *task, int fd, unsigned int events) { return 0; }
int hev_task_del_fd (HevTask *task, int fd) { return 0; }
int hev_task_mutex_lock (HevTaskMutex *mutex) { assert(++mutex_depth == 1); return 0; }
int hev_task_mutex_unlock (HevTaskMutex *mutex) { assert(--mutex_depth == 0); return 0; }
void hev_logger_log (HevLoggerLevel level, const char *fmt, ...) {}
HevConfigServer *hev_config_get_socks5_server (void) { return &server; }
int hev_config_get_misc_udp_copy_buffer_nums (void) { return 8; }
int hev_socks5_udp_get_fd (HevSocks5UDP *self) { return HEV_SOCKS5_CLIENT_UDP(self)->fd; }
void hev_free (void *ptr) { free(ptr); }
u8_t pbuf_free (struct pbuf *p) { free(p); return 1; }
void hev_socks5_set_timeout (HevSocks5 *self, int timeout) { self->timeout = timeout; }
int hev_socks5_task_io_yielder (HevTaskYieldType type, void *data)
{ HEV_SOCKS5(data)->timeout = 0; return -1; }
HevListNode *hev_socks5_session_get_node (HevSocks5Session *self)
{ return &HEV_SOCKS5_SESSION_UDP(self)->data.node; }
void hev_socks5_tunnel_update_session (HevListNode *node) {}
void udp_recv (struct udp_pcb *pcb, udp_recv_fn fn, void *arg)
{ assert(mutex_depth); pcb->recv = fn; pcb->recv_arg = arg; }
void udp_remove (struct udp_pcb *pcb) { assert(mutex_depth); detached++; }
int hev_socks5_client_connect (HevSocks5Client *self, const char *addr, int port)
{
    int pair[2];
    reconnects++;
    assert(HEV_SOCKS5(self)->fd == -1);
    assert(HEV_SOCKS5_CLIENT_UDP(self)->fd == -1);
    assert(!HEV_SOCKS5(self)->udp_associated);
    if (fail_connect) return -1;
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    HEV_SOCKS5(self)->fd = pair[0]; peer = pair[1];
    return 0;
}
int hev_socks5_client_handshake (HevSocks5Client *self, int pipeline)
{
    assert(pipeline);
    if (fail_auth) return -1;
    HEV_SOCKS5_CLIENT_UDP(self)->fd = socket(AF_INET, SOCK_DGRAM, 0);
    assert(HEV_SOCKS5_CLIENT_UDP(self)->fd >= 0);
    HEV_SOCKS5(self)->udp_associated = 1;
    HEV_SOCKS5(self)->timeout = 60000;
    return 0;
}
int hev_socks5_udp_sendmmsg (HevSocks5UDP *self, HevSocks5UDPMsg *messages, unsigned int count)
{
    assert(reconnects == 1); /* Baseline sends first packet to retired socket. */
    assert(count == 1 && messages[0].len == 5);
    assert(memcmp(messages[0].buf, "first", 5) == 0);
    assert(HEV_SOCKS5(self)->udp_associated);
    sent++;
    return 1;
}
int hev_socks5_udp_recvmmsg (HevSocks5UDP *self, HevSocks5UDPMsg *messages,
                             unsigned int count, int nonblock)
{ errno = EAGAIN; return -1; }
int hev_socks5_addr_into_lwip (const HevSocks5Addr *addr, ip_addr_t *ip, uint16_t *port)
{ abort(); }
struct pbuf *pbuf_alloc_reference (void *payload, u16_t length, pbuf_type type) { abort(); }
err_t udp_sendfrom (struct udp_pcb *pcb, struct pbuf *p, const ip_addr_t *ip, u16_t port) { abort(); }

static void run_case (int queued, int stop, int connect_error, int auth_error)
{
    HevSocks5SessionUDP session = {0};
    struct udp_pcb pcb = {0};
    int pair[2];
    reconnects = sent = detached = 0;
    fail_connect = connect_error; fail_auth = auth_error;
    server.pipeline = 1;
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) == 0);
    close(pair[1]);
    HEV_SOCKS5(&session)->fd = pair[0];
    HEV_SOCKS5(&session)->type = HEV_SOCKS5_TYPE_UDP_IN_UDP;
    HEV_SOCKS5(&session)->timeout = stop ? 0 : 60000;
    HEV_SOCKS5(&session)->udp_associated = 1;
    session.base.fd = socket(AF_INET, SOCK_DGRAM, 0);
    session.pcb = &pcb;
    if (queued) {
        HevSocks5UDPFrame *f = calloc(1, sizeof(*f));
        f->data = calloc(1, sizeof(struct pbuf));
        f->data->payload = "first"; f->data->len = f->data->tot_len = 5;
        hev_list_add_tail(&session.frame_list, &f->node); session.frames = 1;
    }
    hev_socks5_session_udp_splice(HEV_SOCKS5_SESSION(&session));
    assert(reconnects == (queued && !stop));
    assert(sent == (queued && !stop && !connect_error && !auth_error));
    assert(detached == (!queued && !stop));
    while (session.frame_list.head) {
        HevSocks5UDPFrame *f = container_of(session.frame_list.head, HevSocks5UDPFrame, node);
        hev_list_del(&session.frame_list, &f->node); pbuf_free(f->data); free(f);
    }
    if (HEV_SOCKS5(&session)->fd >= 0) close(HEV_SOCKS5(&session)->fd);
    if (session.base.fd >= 0) close(session.base.fd);
    if (peer >= 0) { close(peer); peer = -1; }
}
int main (void)
{
    for (int i = 0; i < 1000; i++) {
        run_case(1,0,0,0); run_case(0,0,0,0); run_case(1,1,0,0);
        run_case(1,0,1,0); run_case(1,0,0,1);
    }
    puts("PASS UDP retired association: queued packet reauthenticates once; idle detaches; STOP/auth/connect failure never replay");
}
