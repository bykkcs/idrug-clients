/* Actual HEV forwarding function and ring; real nonblocking socket input.
 * The lwIP double retains pointers until simulated ACKs, like zero-copy
 * tcp_write, and enforces the pinned write signature and send capacity. */
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/socket.h>
#include "hev-socks5-session-tcp.c"

enum { TEST_INPUT_LIMIT = 262144, MAX_WRITES = 2048 };
static struct {
    const unsigned char *data;
    size_t length;
} outstanding[MAX_WRITES];
static unsigned char expected[TEST_INPUT_LIMIT], received[TEST_INPUT_LIMIT];
static size_t accepted, delivered, outstanding_count;
static unsigned writes, outputs, wakes, shutdowns, aborts, terminated;
static unsigned fail_writes, fail_outputs, fail_shutdowns;
static err_t terminal_write;
static err_t output_error;
static size_t released_receive, credited_receive;
static int mutex_depth;

int hev_task_mutex_lock (HevTaskMutex *mutex)
{ (void)mutex; assert (++mutex_depth == 1); return 0; }
int hev_task_mutex_unlock (HevTaskMutex *mutex)
{ (void)mutex; assert (--mutex_depth == 0); return 0; }
/* Production scheduling is covered by hev_timer_regression.c; ensure both
 * forwarding directions call its hook before releasing the stack mutex. */
void hev_socks5_tunnel_check_tcp_timer (struct tcp_pcb *pcb)
{ (void)pcb; assert (mutex_depth == 1); }
void hev_task_wakeup (HevTask *task) { (void)task; wakes++; }
void hev_logger_log (HevLoggerLevel level, const char *fmt, ...)
{ (void)level; (void)fmt; }
void hev_socks5_session_terminate (HevSocks5Session *session)
{ (void)session; terminated++; }
void tcp_arg (struct tcp_pcb *pcb, void *arg) { pcb->callback_arg = arg; }
void tcp_recv (struct tcp_pcb *pcb, tcp_recv_fn fn) { pcb->recv = fn; }
void tcp_sent (struct tcp_pcb *pcb, tcp_sent_fn fn) { pcb->sent = fn; }
void tcp_err (struct tcp_pcb *pcb, tcp_err_fn fn) { pcb->errf = fn; }
void tcp_poll (struct tcp_pcb *pcb, tcp_poll_fn fn, u8_t interval)
{ pcb->poll = fn; pcb->pollinterval = interval; }
void pbuf_cat (struct pbuf *head, struct pbuf *tail)
{ (void)head; (void)tail; assert(!"unexpected receive in sender test"); }
struct pbuf *pbuf_free_header (struct pbuf *head, u16_t length)
{
    released_receive += length;
    while (length && head) {
        if (length >= head->len) {
            length -= head->len;
            head = head->next;
        } else {
            head->payload = (unsigned char *)head->payload + length;
            head->len -= length;
            length = 0;
        }
    }
    assert(length == 0);
    return head;
}
void tcp_recved (struct tcp_pcb *pcb, u16_t length)
{ (void)pcb; credited_receive += length; }
void tcp_abort (struct tcp_pcb *pcb)
{
    assert(!pcb->recv && !pcb->sent && !pcb->errf && !pcb->poll);
    assert(!pcb->callback_arg);
    outstanding_count = 0;
    aborts++;
}
err_t tcp_write (struct tcp_pcb *pcb, const void *data, u16_t length, u8_t flags)
{
    writes++;
    assert(length != 0);
    assert(flags == 0);
    assert(length <= pcb->snd_buf);
    assert(pcb->snd_queuelen < TCP_SND_QUEUELEN);
    if (terminal_write) return terminal_write;
    if (fail_writes) { fail_writes--; return ERR_MEM; }
    assert(accepted + length <= TEST_INPUT_LIMIT);
    assert(memcmp(data, expected + accepted, length) == 0);
    assert(outstanding_count < MAX_WRITES);
    outstanding[outstanding_count].data = data;
    outstanding[outstanding_count++].length = length;
    accepted += length;
    pcb->snd_buf -= length;
    return ERR_OK;
}
err_t tcp_output (struct tcp_pcb *pcb)
{
    (void)pcb;
    outputs++;
    if (fail_outputs) { fail_outputs--; return output_error; }
    return ERR_OK;
}
err_t tcp_shutdown (struct tcp_pcb *pcb, int rx, int tx)
{
    (void)pcb;
    assert(!rx && tx);
    if (fail_shutdowns) { fail_shutdowns--; return ERR_MEM; }
    shutdowns++;
    return ERR_OK;
}

static void reset (void)
{
    size_t i;
    accepted = delivered = outstanding_count = 0;
    writes = outputs = wakes = shutdowns = aborts = terminated = 0;
    fail_writes = fail_outputs = fail_shutdowns = 0;
    terminal_write = ERR_OK;
    output_error = ERR_MEM;
    for (i = 0; i < TEST_INPUT_LIMIT; i++)
        expected[i] = (unsigned char)((i * 37 + i / 251) & 255);
    memset(received, 0, sizeof(received));
}

static void start (HevSocks5SessionTCP *session, struct tcp_pcb *pcb,
                   int pair[2], size_t input, size_t ring_size)
{
    reset();
    memset(session, 0, sizeof(*session));
    memset(pcb, 0, sizeof(*pcb));
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    assert(fcntl(pair[1], F_SETFL, O_NONBLOCK) == 0);
    assert(write(pair[0], expected, input) == (ssize_t)input);
    pcb->snd_buf = TCP_SND_BUF;
    pcb->mss = TCP_MSS;
    pcb->snd_wnd_max = TCP_WND;
    session->pcb = pcb;
    session->buffer = calloc(1, sizeof(HevRingBuffer) + ring_size);
    assert(session->buffer);
    session->buffer->max_size = ring_size;
    HEV_SOCKS5(session)->fd = pair[1];
    tcp_arg(pcb, session);
    tcp_recv(pcb, tcp_recv_handler);
    tcp_sent(pcb, tcp_sent_handler);
    tcp_err(pcb, tcp_err_handler);
    tcp_poll(pcb, tcp_poll_handler, 2);
}

static void ack (HevSocks5SessionTCP *session, struct tcp_pcb *pcb)
{
    size_t i;
    for (i = 0; i < outstanding_count; i++) {
        size_t length = outstanding[i].length;
        /* Read only now: catches premature reuse of zero-copy ring storage. */
        assert(memcmp(outstanding[i].data, expected + delivered, length) == 0);
        memcpy(received + delivered, outstanding[i].data, length);
        delivered += length;
        pcb->snd_buf += (u16_t)length;
        assert(tcp_sent_handler(session, pcb, (u16_t)length) == ERR_OK);
    }
    outstanding_count = 0;
}

static void drain (HevSocks5SessionTCP *session, struct tcp_pcb *pcb, size_t input)
{
    unsigned attempts = 0;
    while (delivered < input) {
        assert(++attempts < 100);
        assert(tcp_splice_b(session) >= 0);
        ack(session, pcb);
    }
    assert(accepted == input && delivered == input);
    assert(memcmp(expected, received, input) == 0);
    assert(session->buffer->use_size == 0);
    assert(session->buffer->rda_size == 0);
}

static void finish (HevSocks5SessionTCP *session, int pair[2])
{
    tcp_detach(session);
    assert(!session->pcb && outstanding_count == 0);
    free(session->buffer);
    session->buffer = NULL;
    tcp_detach(session); /* Idempotent destructor after splice teardown. */
    close(pair[0]);
    close(pair[1]);
}

static void boundary (size_t input)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    int pair[2];
    start(&session, &pcb, pair, input, input);
    drain(&session, &pcb, input);
    finish(&session, pair);
    printf("PASS byte-exact boundary %zu\n", input);
}

static void backpressure (unsigned failures, int no_capacity, int full_queue)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    int pair[2];
    unsigned i, previous_wakes;
    start(&session, &pcb, pair, 65536, 65536);
    fail_writes = failures;
    if (no_capacity) pcb.snd_buf = 0;
    if (full_queue) pcb.snd_queuelen = TCP_SND_QUEUELEN - 1;
    for (i = 0; i < (failures ? failures : 3); i++) {
        assert(tcp_splice_b(&session) == 0);
        assert(accepted == 0 && session.buffer->rda_size == 65536);
        assert(session.buffer->use_size == 65536);
        previous_wakes = wakes;
        assert(tcp_poll_handler(&session, &pcb) == ERR_OK);
        assert(wakes == previous_wakes + 1);
    }
    if (no_capacity || full_queue) assert(writes == 0);
    assert(outputs == 0 && !terminated);
    pcb.snd_buf = TCP_SND_BUF;
    pcb.snd_queuelen = 0;
    drain(&session, &pcb, 65536);
    finish(&session, pair);
    printf("PASS backpressure failures=%u capacity=%d queue=%d\n",
           failures, no_capacity, full_queue);
}

static void eof_and_output_retry (err_t retry_error)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    int pair[2];
    start(&session, &pcb, pair, 65536, 65536);
    output_error = retry_error;
    assert(shutdown(pair[0], SHUT_WR) == 0);
    fail_writes = 2;
    assert(tcp_splice_b(&session) == 0);
    assert(tcp_splice_b(&session) == 0);
    assert(!shutdowns);
    fail_outputs = 2;
    assert(tcp_splice_b(&session) == 1);
    assert(session.output_pending && !shutdowns);
    ack(&session, &pcb);
    assert(tcp_splice_b(&session) == 1);
    assert(session.output_pending && !shutdowns);
    ack(&session, &pcb);
    fail_shutdowns = 2;
    assert(tcp_splice_b(&session) == 0);
    assert(tcp_splice_b(&session) == 0);
    assert(!shutdowns);
    assert(tcp_splice_b(&session) == -1);
    assert(shutdowns == 1 && delivered == 65536);
    assert(memcmp(expected, received, delivered) == 0);
    finish(&session, pair);
    printf("PASS EOF after pending data, output error=%d and FIN allocation retries\n",
           retry_error);
}

static void wrapped_ring (void)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    int pair[2];
    start(&session, &pcb, pair, 131072, 65536);
    assert(tcp_splice_b(&session) == 1);
    assert(accepted == TCP_SND_BUF);
    /* Leave a tail outstanding while accepting upstream input over wrap. */
    ack(&session, &pcb);
    assert(tcp_splice_b(&session) == 1);
    assert(session.buffer->use_size == 8);
    assert(tcp_splice_b(&session) == 1);
    assert(session.buffer->rp != 0);
    ack(&session, &pcb);
    drain(&session, &pcb, 131072);
    finish(&session, pair);
    puts("PASS wrapped ring preserves zero-copy bytes and ordering");
}

static void teardown (int terminal)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    int pair[2];
    start(&session, &pcb, pair, 65536, 65536);
    if (terminal) {
        terminal_write = ERR_CONN;
        assert(tcp_splice_b(&session) == -1 && terminated == 1);
        assert(accepted == 0 && session.buffer->rda_size == 65536);
    } else {
        assert(tcp_splice_b(&session) == 1);
        assert(outstanding_count > 0 && session.buffer->rda_size > 0);
    }
    finish(&session, pair);
    assert(aborts == 1);
    printf("PASS teardown pending bytes terminal=%d\n", terminal);
}

static void receive_boundary (void)
{
    HevSocks5SessionTCP session;
    struct tcp_pcb pcb;
    struct pbuf first = {0}, second = {0};
    int pair[2];
    start(&session, &pcb, pair, 0, 65536);
    first.payload = expected;
    first.len = 32768;
    first.next = &second;
    second.payload = expected + 32768;
    second.len = 32768;
    session.queue = &first;
    released_receive = credited_receive = 0;
    assert(tcp_splice_f(&session) == 1);
    assert(read(pair[0], received, 65536) == 65536);
    assert(memcmp(expected, received, 65536) == 0);
    assert(!session.queue && released_receive == 65536 && credited_receive == 65536);
    finish(&session, pair);
    puts("PASS 65536-byte receive credit and pbuf release");
}

int main (void)
{
    const size_t lengths[] = {32768, 65528, 65529, 65534, 65535, 65536,
                              65537, 131072};
    size_t i;
    for (i = 0; i < sizeof(lengths) / sizeof(lengths[0]); i++)
        boundary(lengths[i]);
    backpressure(0, 1, 0);
    backpressure(0, 0, 1);
    backpressure(1, 0, 0);
    backpressure(4, 0, 0);
    eof_and_output_retry(ERR_MEM);
    eof_and_output_retry(ERR_WOULDBLOCK);
    wrapped_ring();
    teardown(0);
    teardown(1);
    receive_boundary();
    return 0;
}
