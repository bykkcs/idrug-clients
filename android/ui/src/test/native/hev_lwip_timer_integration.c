/* Production HEV scheduler + real pinned lwIP TCP timers/allocations/outputs.
 * Only HEV time, allocation failure and the final network interface are fake. */
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <lwip/init.h>
#include <lwip/prot/ip4.h>
#include <lwip/prot/tcp.h>
#include <lwip/inet_chksum.h>

static uint64_t now_ms, stop_ms, fail_alloc_before_ms;
static int fake_clock_gettime (clockid_t clock, struct timespec *ts);
#define clock_gettime fake_clock_gettime
#ifndef IDRUG_TIMER_SOURCE
#define IDRUG_TIMER_SOURCE "hev-socks5-tunnel.c"
#endif
#include IDRUG_TIMER_SOURCE
#undef clock_gettime
#ifdef IDRUG_TIMER_BASELINE
static int tcp_fast_active; /* Baseline uses tcp_tmr unconditionally. */
#endif

static struct netif iface;
static unsigned int outputs, polls, refused_calls, sleeps;
static uint64_t first_output_ms, last_output_ms;
static u8_t last_flags;
static unsigned int udp_rejections;
int hev_config_get_misc_max_session_count (void) { return 2; }

static void reject_udp (void *arg, struct udp_pcb *pcb, struct pbuf *p,
                       const ip_addr_t *addr, u16_t port)
{
    /* Initial pretend-PCB callback does not own p; udp_input retries it only
     * if admission succeeded. This models the real full-budget path. */
    udp_rejections++;
    udp_remove (pcb);
}

static void verify_udp_admission (void)
{
    struct udp_pcb *listener = udp_new_ip_type (IPADDR_TYPE_V4);
    assert (listener);
    netif_set_flags (&iface, NETIF_FLAG_PRETEND_UDP);
    listener->pretend_netif_idx = netif_get_index (&iface);
    assert (udp_bind (listener, NULL, 0) == ERR_OK);
    udp_recv (listener, reject_udp, NULL);
    unsigned char packet[28] = {
        0x45, 0, 0, 28, 0, 1, 0, 0, 64, 17, 0, 0,
        192, 0, 2, 123, 198, 51, 100, 1,
        0xc3, 0x50, 0xcf, 0x08, 0, 8, 0, 0
    };
    u16_t checksum = inet_chksum (packet, 20);
    memcpy (packet + 10, &checksum, 2);
    struct pbuf *p = pbuf_alloc (PBUF_RAW, sizeof (packet), PBUF_RAM);
    assert (p && pbuf_take (p, packet, sizeof (packet)) == ERR_OK);
    assert (ip4_input (p, &iface) == ERR_OK);
    assert (udp_rejections == 1); /* no allocation/reject/retry busy loop */
    assert (udp_pcbs == listener && listener->next == NULL);
    udp_remove (listener);
    session_count = 1;
    assert (hev_socks5_tunnel_admit_session ());
    session_count = 2;
    assert (!hev_socks5_tunnel_admit_session ());
    session_count = 0;
    puts ("PASS UDP admission rejection frees packet once and cannot spin; session budget has exact boundary");
}

static int fake_clock_gettime (clockid_t clock, struct timespec *ts)
{
    assert (clock == CLOCK_MONOTONIC);
    ts->tv_sec = now_ms / 1000;
    ts->tv_nsec = (now_ms % 1000) * 1000000;
    return 0;
}
void *hev_malloc (size_t n) { return now_ms < fail_alloc_before_ms ? NULL : malloc (n); }
void *hev_calloc (size_t n, size_t s) { return now_ms < fail_alloc_before_ms ? NULL : calloc (n, s); }
void hev_free (void *p) { free (p); }
int hev_task_mutex_lock (HevTaskMutex *m) { (void)m; return 0; }
int hev_task_mutex_unlock (HevTaskMutex *m) { (void)m; return 0; }
HevTask *hev_task_self (void) { return task_lwip_timer; }
void hev_task_wakeup (HevTask *task) { (void)task; }
void hev_logger_log (HevLoggerLevel l, const char *f, ...) { (void)l; (void)f; }
u32_t sys_now (void) { return (u32_t)now_ms; }
unsigned int lwip_port_rand (void) { return 12345; }
unsigned int hev_task_sleep (unsigned int ms)
{
    assert (ms > 0);
    sleeps++;
    now_ms += ms;
    if (now_ms >= stop_ms) {
        now_ms = stop_ms;
        WRITE_ONCE (run, 0);
    }
    return 0;
}
void hev_task_yield (HevTaskYieldType type)
{
    assert (type == HEV_TASK_WAITIO);
    now_ms = stop_ms;
    WRITE_ONCE (run, 0);
}

static err_t capture (struct netif *n, struct pbuf *p, const ip4_addr_t *address)
{
    struct ip_hdr ip;
    struct tcp_hdr header;
    (void)n; (void)address;
    assert (pbuf_copy_partial (p, &ip, sizeof (ip), 0) == sizeof (ip));
    assert (IPH_PROTO (&ip) == IP_PROTO_TCP);
    assert (pbuf_copy_partial (p, &header, sizeof (header), IPH_HL_BYTES (&ip)) == sizeof (header));
    if (!outputs) first_output_ms = now_ms;
    outputs++;
    last_output_ms = now_ms;
    last_flags = TCPH_FLAGS (&header);
    return ERR_OK;
}
static err_t initialize (struct netif *n) { n->output = capture; n->mtu = 1400; return ERR_OK; }
static err_t count_poll (void *arg, struct tcp_pcb *pcb) { (void)arg; (void)pcb; polls++; return ERR_OK; }
static err_t receive_refused (void *arg, struct tcp_pcb *pcb, struct pbuf *p, err_t err)
{
    (void)arg; (void)pcb;
    assert (err == ERR_OK);
    refused_calls++;
    if (refused_calls < 3) return ERR_MEM;
    pbuf_free (p);
    return ERR_OK;
}
static struct tcp_pcb *new_pcb (void)
{
    struct tcp_pcb *pcb = tcp_new ();
    assert (pcb);
    pcb->state = ESTABLISHED;
    IP_ADDR4 (&pcb->local_ip, 192, 0, 2, 1);
    IP_ADDR4 (&pcb->remote_ip, 192, 0, 2, 2);
    pcb->local_port = 10000;
    pcb->remote_port = 443;
    pcb->snd_wnd = pcb->snd_wnd_max = TCP_WND;
    pcb->cwnd = 2 * TCP_MSS;
    TCP_REG_ACTIVE (pcb);
    return pcb;
}
static void reset_test (void)
{
    fail_alloc_before_ms = 0;
    while (tcp_active_pcbs) tcp_abort (tcp_active_pcbs);
    while (tcp_tw_pcbs) tcp_abort (tcp_tw_pcbs);
    now_ms = 0;
    outputs = polls = refused_calls = sleeps = 0;
    first_output_ms = last_output_ms = 0;
    tcp_fast_active = 0;
    assert (!run);
}
static void execute (uint64_t until)
{
    stop_ms = until;
    WRITE_ONCE (run, 1);
    lwip_timer_task_entry (NULL);
}

int main (void)
{
    ip4_addr_t address, mask, gateway;
    struct tcp_pcb *pcb;
    lwip_init ();
    IP4_ADDR (&address, 192, 0, 2, 1);
    IP4_ADDR (&mask, 255, 255, 255, 0);
    IP4_ADDR (&gateway, 0, 0, 0, 0);
    assert (netif_add (&iface, &address, &mask, &gateway, NULL, initialize, ip_input));
    netif_set_default (&iface);
    netif_set_up (&iface);
    netif_set_link_up (&iface);

    reset_test ();
    pcb = new_pcb ();
    tcp_poll (pcb, count_poll, 2);
    u32_t initial_ticks = tcp_ticks;
    execute (60001);
    assert (tcp_ticks - initial_ticks == 120 && polls == 60 && outputs == 0);
#ifdef IDRUG_TIMER_BASELINE
    assert (sleeps == 241);
    puts ("BASELINE real lwIP idle: 240 timer deadlines, 120 slow ticks, 60 polls, zero packets in 60s");
#else
    assert (sleeps == 121);
    puts ("PASS real lwIP idle: 120 timer deadlines, 120 slow ticks, 60 polls, zero packets in 60s");
#endif

    reset_test ();
    pcb = new_pcb ();
    tcp_set_flags (pcb, TF_ACK_DELAY);
    tcp_fast_active = 1;
    execute (1001);
    assert (outputs == 1 && first_output_ms == 250 && (last_flags & TCP_ACK));
    assert (!(pcb->flags & TF_ACK_DELAY));
    puts ("PASS real delayed ACK emitted at 250ms and fast timer disarms");

    reset_test ();
    pcb = new_pcb ();
    pcb->rto = 2;
    assert (tcp_write (pcb, "payload", 7, TCP_WRITE_FLAG_COPY) == ERR_OK);
    assert (tcp_output (pcb) == ERR_OK && pcb->unacked);
    execute (1001);
    assert (outputs == 2 && first_output_ms == 0 && last_output_ms == 750 && pcb->nrtx == 1);
    puts ("PASS real retransmission: baseline initial phase and 500ms tick preserved");

    reset_test ();
    pcb = new_pcb ();
    fail_alloc_before_ms = 300;
    assert (tcp_shutdown (pcb, 0, 1) == ERR_OK && (pcb->flags & TF_CLOSEPEND));
    tcp_fast_active = 1;
    execute (501);
    assert (outputs == 1 && first_output_ms == 500 && (last_flags & TCP_FIN));
    assert (!(pcb->flags & TF_CLOSEPEND));
    puts ("PASS real FIN allocation retry at 250ms, successful FIN at 500ms");

    reset_test ();
    pcb = new_pcb ();
    pcb->refused_data = pbuf_alloc (PBUF_RAW, 7, PBUF_RAM);
    assert (pcb->refused_data);
    tcp_recv (pcb, receive_refused);
    tcp_fast_active = 1;
    execute (751);
    assert (refused_calls == 3 && !pcb->refused_data);
    puts ("PASS real refused-data callbacks retry at 250/500/750ms");

    reset_test ();
    pcb = new_pcb ();
    TCP_RMV_ACTIVE (pcb);
    pcb->state = TIME_WAIT;
    pcb->tmr = tcp_ticks;
    TCP_REG (&tcp_tw_pcbs, pcb);
    execute (2 * TCP_MSL + TCP_SLOW_INTERVAL + 1);
    assert (!tcp_tw_pcbs && !tcp_active_pcbs && !outputs);
    puts ("PASS real TIME_WAIT expiry is preserved without fast timer callbacks");
    reset_test ();
    verify_udp_admission ();
    netif_remove (&iface);
    return 0;
}
