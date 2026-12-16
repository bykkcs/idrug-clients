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
enum Fault { NONE, BLOCKED, NO_PBUF, NO_HEADER, NO_SPACE, BAD_ADDR, BAD_TUN, BAD_RECV, BAD_SEND };
static enum Fault fault;
static int reads, delivered, yields, waits, refs, releases;
static HevSocks5Addr source, unsupported;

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
u8_t pbuf_free (struct pbuf *p) { releases++; free(p); return 1; }
void hev_socks5_set_timeout (HevSocks5 *self, int timeout) { self->timeout = timeout; }
int hev_socks5_task_io_yielder (HevTaskYieldType type, void *data)
{
    assert(!mutex_depth);
    if (type == HEV_TASK_WAITIO) waits++;
    else if (++yields <= 2) return 0;
    HEV_SOCKS5(data)->timeout = 0;
    return -1;
}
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
    assert(reconnects == (fault == NONE)); /* Never send to a retired socket. */
    assert(count == 1 && messages[0].len == 5);
    assert(memcmp(messages[0].buf, "first", 5) == 0);
    assert(HEV_SOCKS5(self)->udp_associated);
    sent++;
    if (fault == BAD_SEND) { errno = ECONNREFUSED; return -1; }
    return 1;
}
int hev_socks5_udp_recvmmsg (HevSocks5UDP *self, HevSocks5UDPMsg *messages,
                             unsigned int count, int nonblock)
{
    assert(count == 8 && nonblock);
    if (fault == BAD_RECV) { reads++; errno = ECONNREFUSED; return -1; }
    if (fault == NONE || fault == BAD_SEND || ++reads > 2) { errno = EAGAIN; return -1; }
    /* Two messages from the same batch, then one from the next batch. */
    int n = reads == 1 ? 2 : 1;
    for (int i = 0; i < n; i++) {
        messages[i].addr = fault == BAD_ADDR && reads == 1 && i == 0 ? &unsupported : &source;
        *(char *)messages[i].buf = reads == 1 ? 'A' + i : 'C';
        messages[i].len = 1;
    }
    return n;
}
int hev_socks5_addr_into_lwip (const HevSocks5Addr *addr, ip_addr_t *ip, uint16_t *port)
{ if (addr == &unsupported) return -1; ip_addr_set_zero(ip); *port = 443; return 0; }
struct pbuf *pbuf_alloc_reference (void *payload, u16_t length, pbuf_type type)
{
    assert(type == PBUF_REF && length == 1);
    if (fault == NO_PBUF && *(char *)payload == 'A') return NULL;
    struct pbuf *p = calloc(1, sizeof(*p));
    p->payload = payload; p->len = p->tot_len = length; refs++;
    return p;
}
err_t udp_sendfrom (struct udp_pcb *pcb, struct pbuf *p, const ip_addr_t *ip, u16_t port)
{
    assert(mutex_depth == 1 && port == 443);
    char payload = *(char *)p->payload;
    if (fault == NO_SPACE && reads == 1) return ERR_BUF; /* Entire batch lost. */
    if (payload == 'A') {
        if (fault == BLOCKED) return ERR_WOULDBLOCK;
        if (fault == NO_HEADER) return ERR_MEM;
        assert(fault == BAD_TUN);
        return ERR_IF;
    }
    assert(payload == (fault == NO_SPACE ? 'C' : 'B') + delivered);
    delivered++;
    return ERR_OK;
}

static void release_sockets (HevObject *base)
{
    assert(detached == 1 && !mutex_depth);
    int fd = HEV_SOCKS5(base)->fd;
    if (fd >= 0) assert(close(fd) == 0);
    fd = HEV_SOCKS5_CLIENT_UDP(base)->fd;
    if (fd >= 0) assert(close(fd) == 0);
}
HevObjectClass *hev_socks5_client_udp_class (void)
{
    static HevSocks5ClientUDPClass parent;
    HEV_OBJECT_CLASS(&parent)->destruct = release_sockets;
    return HEV_OBJECT_CLASS(&parent);
}

static void run_case (int queued, int stop, int connect_error, int auth_error)
{
    HevSocks5SessionUDP session = {0};
    struct udp_pcb pcb = {0};
    int pair[2];
    reconnects = sent = detached = 0;
    reads = delivered = yields = waits = refs = releases = 0;
    fail_connect = connect_error; fail_auth = auth_error;
    server.pipeline = 1;
    assert(socketpair(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK, 0, pair) == 0);
    if (fault == NONE) close(pair[1]);
    else peer = pair[1];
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
    assert(reconnects == (fault == NONE && queued && !stop));
    assert(sent == (queued && !stop && !connect_error && !auth_error));
    assert(detached == (fault == NONE && !queued && !stop));
    if (fault == BAD_SEND || fault == BAD_RECV || fault == BAD_TUN) {
        assert(!yields && !waits && !delivered);
        assert(reads == (fault == BAD_SEND ? 0 : 1));
    } else if (fault != NONE) {
        assert(delivered == (fault == NO_SPACE ? 1 : 2) && reads == 3);
        assert(yields == 2 && waits == 1);
    }
    hev_socks5_session_udp_destruct(HEV_OBJECT(&session));
    assert(detached == 1 && releases == refs + queued);
    if (peer >= 0) { close(peer); peer = -1; }
}
int main (void)
{
    for (int i = 0; i < 1000; i++) {
        run_case(1,0,0,0); run_case(0,0,0,0); run_case(1,1,0,0);
        run_case(1,0,1,0); run_case(1,0,0,1);
        for (fault = BLOCKED; fault <= BAD_SEND; fault++)
            run_case(fault == BAD_SEND, 0, 0, 0);
        fault = NONE;
    }
    puts("PASS UDP retired association: queued packet reauthenticates once; idle detaches; STOP/auth/connect failure never replay");
    puts("PASS UDP pressure: later packets survive transient failure; fatal errors release association and queue");
}
