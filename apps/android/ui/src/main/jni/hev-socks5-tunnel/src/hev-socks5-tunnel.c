/*
 ============================================================================
 Name        : hev-socks5-tunnel.c
 Author      : hev <r@hev.cc>
 Copyright   : Copyright (c) 2019 - 2025 hev
 Description : Socks5 Tunnel
 ============================================================================
 */

#include <errno.h>
#include <signal.h>
#include <string.h>
#include <stdatomic.h>
#include <stdint.h>
#include <time.h>
#include <sys/ioctl.h>

#include <lwip/tcp.h>
#include <lwip/udp.h>
#include <lwip/nd6.h>
#include <lwip/netif.h>
#include <lwip/ip4_frag.h>
#include <lwip/ip6_frag.h>
#include <lwip/priv/tcp_priv.h>
#include <lwip/priv/nd6_priv.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-mutex.h>
#include <hev-task-system.h>
#include <hev-memory-allocator.h>

#include "hev-exec.h"
#include "hev-config.h"
#include "hev-logger.h"
#include "hev-tunnel.h"
#include "hev-compiler.h"
#include "hev-mapped-dns.h"
#include "hev-config-const.h"
#include "hev-socks5-session-tcp.h"
#include "hev-socks5-session-udp.h"

#include "hev-socks5-tunnel.h"

enum
{
    SYNC_SEND = 1 << 0,
    SYNC_SENT = 1 << 1,
    SYNC_WAIT = 1 << 2,
    SYNC_STOP = 1 << 3,
};

static int run;
static atomic_int tsync;

static int tun_fd = -1;
static int tun_fd_local;
static int session_count;
static int event_fds[2] = { -1, -1 };

/* JNI may sample counters concurrently with the only writer (the HEV event
 * loop). Each value is independent. Relaxed loads/stores avoid a data race
 * without a locked read-modify-write on every packet. */
static atomic_size_t stat_tx_packets;
static atomic_size_t stat_rx_packets;
static atomic_size_t stat_tx_bytes;
static atomic_size_t stat_rx_bytes;

static inline void
stat_add (atomic_size_t *counter, size_t delta)
{
    size_t value = atomic_load_explicit (counter, memory_order_relaxed);
    atomic_store_explicit (counter, value + delta, memory_order_relaxed);
}

static struct netif *netif;
static struct tcp_pcb *tcp;
static struct udp_pcb *udp;

static HevTaskMutex mutex;
static HevTask *task_event;
static HevTask *task_lwip_io;
static HevTask *task_lwip_timer;
static HevList session_set;
static int tcp_fast_active;

static int
lwip_tcp_fast_pending (void)
{
    struct tcp_pcb *pcb;

    /* Only timer callbacks scan the list, never the per-packet hot path. */
    for (pcb = tcp_active_pcbs; pcb; pcb = pcb->next)
        if ((pcb->flags & (TF_ACK_DELAY | TF_CLOSEPEND)) || pcb->refused_data)
            return 1;
    return 0;
}

static void
lwip_tcp_fast_timer (void)
{
    tcp_fasttmr ();
    tcp_fast_active = lwip_tcp_fast_pending ();
}

static void
lwip_tcp_slow_timer (void)
{
    /* Keep the stack's 500ms tick for retransmission, keepalive, poll and
     * TIME_WAIT. A slow callback can itself create ACK/FIN retry work. */
    tcp_slowtmr ();
    if (lwip_tcp_fast_pending ())
        tcp_fast_active = 1;
}

typedef struct
{
    uint64_t due;
    unsigned int interval;
    void (*callback) (void);
} LwipDeadline;

static LwipDeadline deadlines[] = {
    { 0, TCP_FAST_INTERVAL, lwip_tcp_fast_timer },
    { 0, TCP_SLOW_INTERVAL, lwip_tcp_slow_timer },
#if IP_REASSEMBLY
    { 0, IP_TMR_INTERVAL, ip_reass_tmr },
#endif
#if LWIP_IPV6
    { 0, ND6_TMR_INTERVAL, nd6_tmr },
#if LWIP_IPV6_REASS
    { 0, IP6_REASS_TMR_INTERVAL, ip6_reass_tmr },
#endif
#endif
};

static uint64_t
lwip_timer_now (void)
{
    struct timespec ts;

    clock_gettime (CLOCK_MONOTONIC, &ts);
    return (uint64_t) ts.tv_sec * 1000 + (uint64_t) ts.tv_nsec / 1000000;
}

#if LWIP_IPV6
static int
lwip_nd6_pending (void)
{
    struct netif *iface;
    int i;

    for (i = 0; i < LWIP_ND6_NUM_NEIGHBORS; i++)
        if (neighbor_cache[i].state != ND6_NO_ENTRY)
            return 1;
    for (i = 0; i < LWIP_ND6_NUM_DESTINATIONS; i++)
        if (!ip6_addr_isany (&destination_cache[i].destination_addr))
            return 1;
    for (i = 0; i < LWIP_ND6_NUM_ROUTERS; i++)
        if (default_router_list[i].neighbor_entry)
            return 1;
    for (i = 0; i < LWIP_ND6_NUM_PREFIXES; i++)
        if (prefix_list[i].netif)
            return 1;
    NETIF_FOREACH (iface) {
        for (i = 0; i < LWIP_IPV6_NUM_ADDRESSES; i++) {
            u8_t state = netif_ip6_addr_state (iface, i);

            if (ip6_addr_istentative (state))
                return 1;
#if LWIP_IPV6_ADDRESS_LIFETIMES
            if (!ip6_addr_isinvalid (state) &&
                !netif_ip6_addr_isstatic (iface, i)) {
                u32_t valid = netif_ip6_addr_valid_life (iface, i);
                u32_t preferred = netif_ip6_addr_pref_life (iface, i);

                if (!ip6_addr_life_isinfinite (valid) ||
                    (!ip6_addr_life_isinfinite (preferred) &&
                     (preferred || state == IP6_ADDR_PREFERRED)))
                    return 1;
            }
#endif
        }
#if LWIP_IPV6_SEND_ROUTER_SOLICIT
        if (iface->rs_count && netif_is_up (iface) &&
            netif_is_link_up (iface) &&
            !ip6_addr_isinvalid (netif_ip6_addr_state (iface, 0)) &&
            !ip6_addr_isduplicated (netif_ip6_addr_state (iface, 0)))
            return 1;
#endif
    }
    return 0;
}
#endif

/* The timer task supplies its tick time. Packet and session callbacks
 * sample the clock once only if at least one deadline needs arming. */
#define LWIP_TIMER_UNSAMPLED UINT64_MAX

/* All callers run on HEV's event loop with the lwIP mutex held. Session
 * counts omit half-open and TIME_WAIT PCBs, so query the stack itself. */
static void
lwip_timer_update (uint64_t now)
{
    const int running = READ_ONCE (run);

    if (!tcp_active_pcbs || !running)
        tcp_fast_active = 0;
    int pending[] = {
        tcp_fast_active,
        tcp_active_pcbs != NULL || tcp_tw_pcbs != NULL,
#if IP_REASSEMBLY
        ip_reass_pending (),
#endif
#if LWIP_IPV6
        lwip_nd6_pending (),
#if LWIP_IPV6_REASS
        ip6_reass_pending (),
#endif
#endif
    };
    unsigned int i;
    int changed = 0;

    for (i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++) {
        LwipDeadline *d = &deadlines[i];

        if (!running || !pending[i]) {
            if (!d->due)
                continue;
            d->due = 0;
            changed = 1;
        } else if (!d->due) {
            if (now == LWIP_TIMER_UNSAMPLED)
                now = lwip_timer_now ();
            /* tcp_tmr starts its slow phase on the first fast tick. Preserve
             * that initial 250ms phase, then use the normal 500ms cadence. */
            d->due = now + (d->callback == lwip_tcp_slow_timer
                               ? TCP_FAST_INTERVAL : d->interval);
            changed = 1;
        }
    }
    if (changed && READ_ONCE (run) && task_lwip_timer &&
        hev_task_self () != task_lwip_timer)
        hev_task_wakeup (task_lwip_timer);
}

/* Application-side tcp_recved/output/shutdown can defer an ACK or FIN without
 * another TUN packet. Inspect only that PCB, with the lwIP mutex still held. */
void
hev_socks5_tunnel_check_tcp_timer (struct tcp_pcb *pcb)
{
    if (pcb && !tcp_fast_active &&
        ((pcb->flags & (TF_ACK_DELAY | TF_CLOSEPEND)) || pcb->refused_data)) {
        tcp_fast_active = 1;
        lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    }
}

static int
task_io_yielder (HevTaskYieldType type, void *data)
{
    hev_task_yield (type);

    return READ_ONCE (run) ? 0 : -1;
}

static err_t
netif_output_handler (struct netif *netif, struct pbuf *p)
{
    ssize_t s;

    s = hev_tunnel_write (tun_fd, p);
    if (s <= 0) {
        if (errno == EAGAIN)
            return ERR_WOULDBLOCK;
        LOG_W ("socks5 tunnel write");
        return ERR_IF;
    }

    stat_add (&stat_rx_packets, 1);
    stat_add (&stat_rx_bytes, s);

    return ERR_OK;
}

static err_t
netif_output_v4_handler (struct netif *netif, struct pbuf *p,
                         const ip4_addr_t *ipaddr)
{
    return netif_output_handler (netif, p);
}

static err_t
netif_output_v6_handler (struct netif *netif, struct pbuf *p,
                         const ip6_addr_t *ipaddr)
{
    return netif_output_handler (netif, p);
}

static err_t
netif_init_handler (struct netif *netif)
{
    netif->output = netif_output_v4_handler;
    netif->output_ip6 = netif_output_v6_handler;

    return ERR_OK;
}

static void
hev_socks5_tunnel_insert_session (HevListNode *node)
{
    hev_list_add_tail (&session_set, node);
    session_count++;
}

static int
hev_socks5_tunnel_admit_session (void)
{
    int limit = hev_config_get_misc_max_session_count ();
    return !limit || session_count < limit;
}

static void
hev_socks5_tunnel_delete_session (HevListNode *node)
{
    hev_list_del (&session_set, node);
    session_count--;
}

void
hev_socks5_tunnel_update_session (HevListNode *node)
{
    /* Admission no longer evicts the oldest session: no per-packet LRU churn. */
    (void)node;
}

static void
hev_socks5_session_task_entry (void *data)
{
    HevSocks5Session *s = data;

    hev_socks5_session_run (s);

    hev_socks5_tunnel_delete_session (hev_socks5_session_get_node (s));
    hev_object_unref (HEV_OBJECT (s));
    hev_task_mutex_lock (&mutex);
    lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    hev_task_mutex_unlock (&mutex);
}

static err_t
tcp_accept_handler (void *arg, struct tcp_pcb *pcb, err_t err)
{
    HevSocks5SessionTCP *tcp;
    HevListNode *node;
    int stack_size;
    HevTask *task;

    if (err != ERR_OK)
        return err;

    if (!READ_ONCE (run))
        return ERR_RST;

    /* Reject new work at capacity, never evict an established Telegram/call
     * session. lwIP requires ERR_ABRT after an explicit tcp_abort. */
    if (!hev_socks5_tunnel_admit_session ()) {
        tcp_abort (pcb);
        return ERR_ABRT;
    }

    tcp = hev_socks5_session_tcp_new (pcb, &mutex);
    if (!tcp)
        return ERR_MEM;

    stack_size = hev_config_get_misc_task_stack_size ();
    task = hev_task_new (stack_size);
    if (!task) {
        hev_object_unref (HEV_OBJECT (tcp));
        return ERR_MEM;
    }

    hev_socks5_session_set_task (HEV_SOCKS5_SESSION (tcp), task);
    node = hev_socks5_session_get_node (HEV_SOCKS5_SESSION (tcp));
    hev_socks5_tunnel_insert_session (node);
    hev_task_run (task, hev_socks5_session_task_entry, tcp);

    return ERR_OK;
}

static void
dns_recv_handler (void *arg, struct udp_pcb *pcb, struct pbuf *p,
                  const ip_addr_t *addr, u16_t port)
{
    HevMappedDNS *dns = arg;
    struct pbuf *b;
    int res;

    LOG_D ("%p mapped dns handle", dns);

    b = pbuf_alloc (PBUF_TRANSPORT, UDP_BUF_SIZE, PBUF_RAM);
    if (!b)
        goto exit;

    res = hev_mapped_dns_handle (dns, p->payload, p->len, b->payload, b->len);
    if (res < 0)
        goto free;

    b->len = res;
    b->tot_len = res;
    udp_sendfrom (pcb, b, &pcb->local_ip, pcb->local_port);

free:
    pbuf_free (b);
exit:
    pbuf_free (p);
    udp_recv (pcb, NULL, NULL);
    udp_remove (pcb);
}

static void
udp_recv_handler (void *arg, struct udp_pcb *pcb, struct pbuf *p,
                  const ip_addr_t *addr, u16_t port)
{
    HevSocks5SessionUDP *udp;
    HevListNode *node;
    HevMappedDNS *dns;
    int stack_size;
    HevTask *task;

    if (!READ_ONCE (run)) {
        udp_remove (pcb);
        return;
    }

    dns = hev_mapped_dns_get ();
    if (dns && addr->type == IPADDR_TYPE_V4) {
        int faddr = hev_config_get_mapdns_address ();
        int fport = hev_config_get_mapdns_port ();
        if (fport == port && faddr == ip_2_ip4 (addr)->addr) {
            udp_recv (pcb, dns_recv_handler, dns);
            return;
        }
    }

    if (!hev_socks5_tunnel_admit_session ()) {
        udp_remove (pcb);
        return;
    }

    udp = hev_socks5_session_udp_new (pcb, &mutex);
    if (!udp) {
        udp_remove (pcb);
        return;
    }

    stack_size = hev_config_get_misc_task_stack_size ();
    task = hev_task_new (stack_size);
    if (!task) {
        hev_object_unref (HEV_OBJECT (udp));
        return;
    }

    hev_socks5_session_set_task (HEV_SOCKS5_SESSION (udp), task);
    node = hev_socks5_session_get_node (HEV_SOCKS5_SESSION (udp));
    hev_socks5_tunnel_insert_session (node);
    hev_task_run (task, hev_socks5_session_task_entry, udp);
}

static void
event_task_entry (void *data)
{
    HevListNode *node;
    int val;

    LOG_D ("socks5 tunnel event task run");

    hev_task_add_fd (task_event, event_fds[0], POLLIN);

    hev_task_io_read (event_fds[0], &val, sizeof (val), NULL, NULL);

    WRITE_ONCE (run, 0);
    hev_task_wakeup (task_lwip_timer);
    atomic_fetch_and (&tsync, ~SYNC_SENT);

    node = hev_list_first (&session_set);
    for (; node; node = hev_list_node_next (node)) {
        HevSocks5SessionData *sd;

        sd = container_of (node, HevSocks5SessionData, node);
        hev_socks5_session_terminate (sd->self);
    }

    hev_task_join (task_lwip_io);
    hev_task_join (task_lwip_timer);
    hev_task_del_fd (task_event, event_fds[0]);
}

static void
lwip_io_task_entry (void *data)
{
    const unsigned int mtu = hev_config_get_tunnel_mtu ();
    unsigned int retry_ms = 10;

    LOG_D ("socks5 tunnel lwip task run");

    hev_tunnel_add_task (tun_fd, task_lwip_io);

    for (; READ_ONCE (run);) {
        struct pbuf *buf;

        buf = hev_tunnel_read (tun_fd, mtu, task_io_yielder, NULL);
        if (!buf) {
            /* Allocation failure and persistent read errors must not spin on
             * this cooperative event loop, starving tasks that can free RAM.
             * Successful reads have no extra wait; retries cap at 100ms. */
            if (READ_ONCE (run))
                hev_task_sleep (retry_ms);
            retry_ms = LWIP_MIN (retry_ms * 2, 100U);
            continue;
        }
        retry_ms = 10;

        stat_add (&stat_tx_packets, 1);
        stat_add (&stat_tx_bytes, buf->tot_len);

        hev_task_mutex_lock (&mutex);
        if (netif->input (buf, netif) != ERR_OK)
            pbuf_free (buf);
        /* Conservatively give new TCP input one fast tick. The callback
         * disarms itself once ACK/FIN/refused-data work has drained. */
        tcp_fast_active = tcp_active_pcbs != NULL;
        lwip_timer_update (LWIP_TIMER_UNSAMPLED);
        hev_task_mutex_unlock (&mutex);
    }

    hev_tunnel_del_task (tun_fd, task_lwip_io);
}

static void
lwip_timer_task_entry (void *data)
{
    LOG_D ("socks5 tunnel timer task run");

    while (READ_ONCE (run)) {
        uint64_t now, next = UINT64_MAX;
        unsigned int i;

        hev_task_mutex_lock (&mutex);
        now = lwip_timer_now ();
        lwip_timer_update (now);
        for (i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++) {
            LwipDeadline *d = &deadlines[i];

            if (d->due && d->due <= now) {
                d->callback ();
                d->due = now + d->interval;
            }
        }
        lwip_timer_update (now);
        for (i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++)
            if (deadlines[i].due && deadlines[i].due < next)
                next = deadlines[i].due;
        hev_task_mutex_unlock (&mutex);

        /* UDP expiry is already a deadline in each SOCKS session's I/O
         * yielder. It has no dependency on this lwIP maintenance task. */
        if (next == UINT64_MAX)
            hev_task_yield (HEV_TASK_WAITIO);
        else
            hev_task_sleep ((unsigned int) (next - now));
    }
    for (size_t i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++)
        deadlines[i].due = 0;
    tcp_fast_active = 0;
}

static int
tunnel_init (int extern_tun_fd)
{
    const char *script_path, *name, *ipv4, *ipv6;
    int multi_queue, res;
    unsigned int mtu;

    if (extern_tun_fd >= 0) {
        int nonblock = 1;

        res = ioctl (extern_tun_fd, FIONBIO, (char *)&nonblock);
        if (res < 0) {
            LOG_E ("socks5 tunnel non-blocking");
            return -1;
        }

        tun_fd = extern_tun_fd;
        return 0;
    }

    tun_fd_local = 1;
    name = hev_config_get_tunnel_name ();
    multi_queue = hev_config_get_tunnel_multi_queue ();
    tun_fd = hev_tunnel_open (name, multi_queue);
    if (tun_fd < 0) {
        LOG_E ("socks5 tunnel open (%s)", strerror (errno));
        return -1;
    }

    mtu = hev_config_get_tunnel_mtu ();
    res = hev_tunnel_set_mtu (mtu);
    if (res < 0) {
        LOG_E ("socks5 tunnel mtu");
        return -1;
    }

    ipv4 = hev_config_get_tunnel_ipv4_address ();
    if (ipv4) {
        res = hev_tunnel_set_ipv4 (ipv4, 32);
        if (res < 0) {
            LOG_E ("socks5 tunnel ipv4");
            return -1;
        }
    }

    ipv6 = hev_config_get_tunnel_ipv6_address ();
    if (ipv6) {
        res = hev_tunnel_set_ipv6 (ipv6, 128);
        if (res < 0) {
            LOG_E ("socks5 tunnel ipv6");
            return -1;
        }
    }

    res = hev_tunnel_set_state (1);
    if (res < 0) {
        LOG_E ("socks5 tunnel state");
        return -1;
    }

    script_path = hev_config_get_tunnel_post_up_script ();
    if (script_path)
        hev_exec_run (script_path, hev_tunnel_get_name (),
                      hev_tunnel_get_index (), 0);

    return 0;
}

static void
tunnel_fini (void)
{
    const char *script_path;

    if (!tun_fd_local)
        return;

    script_path = hev_config_get_tunnel_pre_down_script ();
    if (script_path)
        hev_exec_run (script_path, hev_tunnel_get_name (),
                      hev_tunnel_get_index (), 1);

    if (tun_fd >= 0) {
        hev_tunnel_close (tun_fd);
        tun_fd_local = 0;
        tun_fd = -1;
    }
}

static int
gateway_init (void)
{
    static struct netif _netif;
    ip4_addr_t addr4, mask, gw;
    ip6_addr_t addr6;

    netif = netif_add_noaddr (&_netif, NULL, netif_init_handler, ip_input);
    if (!netif) {
        LOG_E ("socks5 tunnel netif");
        return -1;
    }

    ip4_addr_set_loopback (&addr4);
    ip4_addr_set_any (&mask);
    ip4_addr_set_any (&gw);
    netif_set_addr (netif, &addr4, &mask, &gw);

    ip6_addr_set_loopback (&addr6);
    netif_add_ip6_address (netif, &addr6, NULL);

    netif_set_up (netif);
    netif_set_link_up (netif);
    netif_set_default (netif);
    netif_set_flags (netif, NETIF_FLAG_PRETEND_TCP);
    netif_set_flags (netif, NETIF_FLAG_PRETEND_UDP);

    if (hev_config_get_tunnel_icmp ())
        netif_set_flags (netif, NETIF_FLAG_PRETEND_ICMP);

    tcp = tcp_new_ip_type (IPADDR_TYPE_ANY);
    if (!tcp) {
        LOG_E ("socks5 tunnel tcp");
        return -1;
    }

    tcp_bind_netif (tcp, netif);
    tcp_bind (tcp, NULL, 0);
    tcp = tcp_listen (tcp);
    tcp_accept (tcp, tcp_accept_handler);

    udp = udp_new_ip_type (IPADDR_TYPE_ANY);
    if (!udp) {
        LOG_E ("socks5 tunnel udp");
        return -1;
    }

    udp_bind_netif (udp, netif);
    udp_bind (udp, NULL, 0);
    udp_recv (udp, udp_recv_handler, NULL);

    return 0;
}

static void
gateway_fini (void)
{
    if (udp) {
        udp_remove (udp);
        udp = NULL;
    }
    if (tcp) {
        tcp_close (tcp);
        tcp = NULL;
    }
    if (netif) {
        netif_remove (netif);
        netif = NULL;
    }
}

static int
event_task_init (void)
{
    int nonblock = 1;
    int res;

    res = socketpair (PF_LOCAL, SOCK_STREAM, 0, event_fds);
    if (res < 0) {
        LOG_E ("socks5 tunnel event");
        return -1;
    }

    res = ioctl (event_fds[0], FIONBIO, (char *)&nonblock);
    if (res < 0) {
        LOG_E ("socks5 tunnel event nonblock");
        return -1;
    }

    task_event = hev_task_new (-1);
    if (!task_event) {
        LOG_E ("socks5 tunnel task event");
        return -1;
    }

    return 0;
}

static void
event_task_fini (void)
{
    if (task_event) {
        hev_task_unref (task_event);
        task_event = NULL;
    }

    if (event_fds[0] >= 0) {
        close (event_fds[0]);
        event_fds[0] = -1;
    }
    if (event_fds[1] >= 0) {
        close (event_fds[1]);
        event_fds[1] = -1;
    }
}

static int
lwip_io_task_init (void)
{
    task_lwip_io = hev_task_new (-1);
    if (!task_lwip_io) {
        LOG_E ("socks5 tunnel task lwip");
        return -1;
    }
    hev_task_set_priority (task_lwip_io, 1);

    return 0;
}

static void
lwip_io_task_fini (void)
{
    if (task_lwip_io) {
        hev_task_unref (task_lwip_io);
        task_lwip_io = NULL;
    }
}

static int
lwip_timer_task_init (void)
{
    task_lwip_timer = hev_task_new (-1);
    if (!task_lwip_timer) {
        LOG_E ("socks5 tunnel task timer");
        return -1;
    }
    hev_task_set_priority (task_lwip_timer, 1);

    return 0;
}

static void
lwip_timer_task_fini (void)
{
    if (task_lwip_timer) {
        hev_task_unref (task_lwip_timer);
        task_lwip_timer = NULL;
    }
}

static int
mapped_dns_init (void)
{
    HevMappedDNS *dns;
    int cache_size;
    int network;
    int netmask;

    network = hev_config_get_mapdns_network ();
    netmask = hev_config_get_mapdns_netmask ();
    cache_size = hev_config_get_mapdns_cache_size ();

    if (!cache_size)
        return 0;

    dns = hev_mapped_dns_new (network, netmask, cache_size);
    if (!dns)
        return -1;

    hev_mapped_dns_put (dns);

    return 0;
}

static void
mapped_dns_fini (void)
{
    HevMappedDNS *dns;

    dns = hev_mapped_dns_get ();
    if (dns) {
        hev_object_unref (HEV_OBJECT (dns));
        hev_mapped_dns_put (NULL);
    }
}

int
hev_socks5_tunnel_init (int tun_fd)
{
    int res;

    LOG_D ("socks5 tunnel init");

    res = tunnel_init (tun_fd);
    if (res < 0)
        goto exit;

    res = gateway_init ();
    if (res < 0)
        goto exit;

    res = event_task_init ();
    if (res < 0)
        goto exit;

    res = lwip_io_task_init ();
    if (res < 0)
        goto exit;

    res = lwip_timer_task_init ();
    if (res < 0)
        goto exit;

    res = mapped_dns_init ();
    if (res < 0)
        goto exit;

    signal (SIGPIPE, SIG_IGN);

    hev_task_mutex_init (&mutex);

    atomic_fetch_or (&tsync, SYNC_SEND);

    return 0;

exit:
    hev_socks5_tunnel_fini ();
    return -1;
}

void
hev_socks5_tunnel_fini (void)
{
    LOG_D ("socks5 tunnel fini");

retry:
    if (atomic_fetch_and (&tsync, ~(SYNC_SEND | SYNC_SENT)) & SYNC_WAIT) {
        usleep (500);
        goto retry;
    }

    mapped_dns_fini ();
    lwip_timer_task_fini ();
    lwip_io_task_fini ();
    event_task_fini ();
    gateway_fini ();
    tunnel_fini ();

    atomic_store_explicit (&stat_tx_packets, 0, memory_order_relaxed);
    atomic_store_explicit (&stat_rx_packets, 0, memory_order_relaxed);
    atomic_store_explicit (&stat_tx_bytes, 0, memory_order_relaxed);
    atomic_store_explicit (&stat_rx_bytes, 0, memory_order_relaxed);
}

int
hev_socks5_tunnel_run (void)
{
    LOG_D ("socks5 tunnel run");

    if (atomic_fetch_and (&tsync, ~SYNC_STOP) & SYNC_STOP)
        return 0;

    task_event = hev_task_ref (task_event);
    hev_task_run (task_event, event_task_entry, NULL);

    task_lwip_io = hev_task_ref (task_lwip_io);
    hev_task_run (task_lwip_io, lwip_io_task_entry, NULL);

    task_lwip_timer = hev_task_ref (task_lwip_timer);
    hev_task_run (task_lwip_timer, lwip_timer_task_entry, NULL);

    WRITE_ONCE (run, 1);
    hev_task_system_run ();

    return 0;
}

void
hev_socks5_tunnel_stop (void)
{
    int res;

    LOG_D ("socks5 tunnel stop");

retry:
    res = atomic_fetch_or (&tsync, SYNC_WAIT);
    if (res & SYNC_WAIT) {
        usleep (500);
        goto retry;
    }

    if (res & SYNC_SEND) {
        res = atomic_fetch_or (&tsync, SYNC_SENT);
        if (!(res & SYNC_SENT)) {
            ssize_t written;
            /* A signal may interrupt this cross-thread wakeup. Do not mark a
             * stop as delivered while the packet worker is still asleep. */
            do {
                written = write (event_fds[1], &res, 1);
            } while (written < 0 && errno == EINTR);
            if (written != 1 && errno != EAGAIN && errno != EWOULDBLOCK)
                atomic_fetch_and (&tsync, ~SYNC_SENT);
        }
    } else {
        atomic_fetch_or (&tsync, SYNC_STOP);
    }

    atomic_fetch_and (&tsync, ~SYNC_WAIT);
}

void
hev_socks5_tunnel_stats (size_t *tx_packets, size_t *tx_bytes,
                         size_t *rx_packets, size_t *rx_bytes)
{
    LOG_D ("socks5 tunnel stats");

    if (tx_packets)
        *tx_packets = atomic_load_explicit (&stat_tx_packets, memory_order_relaxed);

    if (tx_bytes)
        *tx_bytes = atomic_load_explicit (&stat_tx_bytes, memory_order_relaxed);

    if (rx_packets)
        *rx_packets = atomic_load_explicit (&stat_rx_packets, memory_order_relaxed);

    if (rx_bytes)
        *rx_bytes = atomic_load_explicit (&stat_rx_bytes, memory_order_relaxed);
}
