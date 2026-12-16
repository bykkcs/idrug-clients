/* Runs the production timer coroutine against a deterministic HEV clock and
 * scheduler. lwIP timer callbacks count execution; no device power claim. */
#include <assert.h>
#include <stdio.h>
#include <time.h>
#include <hev-socks5-misc.h>
#include <hev-socks5-logger.h>

static int fake_clock_gettime (clockid_t clock, struct timespec *ts);
#define clock_gettime fake_clock_gettime
#include "hev-socks5-tunnel.c"
#undef clock_gettime

struct tcp_pcb *tcp_active_pcbs;
struct tcp_pcb *tcp_tw_pcbs;
struct netif *netif_list;
struct nd6_neighbor_cache_entry neighbor_cache[LWIP_ND6_NUM_NEIGHBORS];
struct nd6_destination_cache_entry destination_cache[LWIP_ND6_NUM_DESTINATIONS];
struct nd6_prefix_list_entry prefix_list[LWIP_ND6_NUM_PREFIXES];
struct nd6_router_list_entry default_router_list[LWIP_ND6_NUM_ROUTERS];

static struct tcp_pcb test_pcb;
static uint64_t now_ms, stop_ms;
static unsigned int tcp_calls, slow_calls, ip4_calls, ip6_calls, nd_calls, sleeps, waits;
static uint64_t first_fast_ms;
static int clear_fast, slow_creates_fast;
static int timer_token, caller_token;
static HevTask *current_task;
static unsigned int wakeups, clock_reads;
static unsigned int last_sleep;
static int ip4_pending, ip6_pending, clear_maintenance;
static struct {
    uint64_t at;
    int tcp_active;
} events[8];
static unsigned int event_count, event_index;

static int
fake_clock_gettime (clockid_t clock, struct timespec *ts)
{
    assert (clock == CLOCK_MONOTONIC);
    clock_reads++;
    ts->tv_sec = (time_t) (now_ms / 1000);
    ts->tv_nsec = (long) (now_ms % 1000) * 1000000;
    return 0;
}

int hev_task_mutex_lock (HevTaskMutex *m) { (void) m; return 0; }
int hev_task_mutex_unlock (HevTaskMutex *m) { (void) m; return 0; }
HevTask *hev_task_self (void) { return current_task; }
void hev_task_wakeup (HevTask *t) { assert (t == task_lwip_timer); wakeups++; }
void hev_logger_log (HevLoggerLevel l, const char *f, ...) { (void) l; (void) f; }
void hev_socks5_logger_log (HevSocks5LoggerLevel l, const char *f, ...)
{ (void) l; (void) f; }
int ip_reass_pending (void) { return ip4_pending; }
int ip6_reass_pending (void) { return ip6_pending; }
void tcp_fasttmr (void) {
    if (!tcp_calls) first_fast_ms = now_ms;
    tcp_calls++;
    if (clear_fast) {
        test_pcb.flags = 0;
        test_pcb.refused_data = NULL;
    }
}
void tcp_slowtmr (void) {
    slow_calls++;
    if (slow_creates_fast) {
        test_pcb.flags |= TF_ACK_DELAY;
        slow_creates_fast = 0;
    }
}
void ip_reass_tmr (void)
{ ip4_calls++; if (clear_maintenance) ip4_pending = 0; }
void ip6_reass_tmr (void)
{ ip6_calls++; if (clear_maintenance) ip6_pending = 0; }
void nd6_tmr (void)
{ nd_calls++; if (clear_maintenance) memset (neighbor_cache, 0, sizeof (neighbor_cache)); }

static void
advance (uint64_t target)
{
    if (event_index < event_count && events[event_index].at <= target &&
        events[event_index].at < stop_ms) {
        now_ms = events[event_index].at;
        tcp_active_pcbs = events[event_index].tcp_active ? &test_pcb : NULL;
        tcp_fast_active = tcp_active_pcbs != NULL;
        event_index++;
        lwip_timer_update (now_ms);
    } else if (target >= stop_ms) {
        now_ms = stop_ms;
        WRITE_ONCE (run, 0);
    } else {
        now_ms = target;
    }
}

unsigned int
hev_task_sleep (unsigned int milliseconds)
{
    uint64_t target = now_ms + milliseconds;
    assert (milliseconds > 0);
    sleeps++;
    last_sleep = milliseconds;
    advance (target);
    return (unsigned int) (target - now_ms);
}

void
hev_task_yield (HevTaskYieldType type)
{
    assert (type == HEV_TASK_WAITIO);
    waits++;
    advance (stop_ms);
}

static void
reset (void)
{
    assert (!run);
    now_ms = 0;
    stop_ms = 60000;
    tcp_calls = slow_calls = ip4_calls = ip6_calls = nd_calls = sleeps = waits = 0;
    clear_fast = slow_creates_fast = 0;
    first_fast_ms = 0;
    wakeups = clock_reads = 0;
    task_lwip_timer = (HevTask *)&timer_token;
    current_task = task_lwip_timer;
    memset (&test_pcb, 0, sizeof (test_pcb));
    ip4_pending = ip6_pending = clear_maintenance = 0;
    event_count = event_index = 0;
    tcp_active_pcbs = tcp_tw_pcbs = NULL;
    session_count = 0;
    memset (&session_set, 0, sizeof (session_set));
    memset (neighbor_cache, 0, sizeof (neighbor_cache));
    for (size_t i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++)
        assert (deadlines[i].due == 0);
}

static void
execute (void)
{
    WRITE_ONCE (run, 1);
    lwip_timer_task_entry (NULL);
    for (size_t i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++)
        assert (deadlines[i].due == 0);
}

int
main (void)
{
    HevListNode udp_node = { 0 };
    HevSocks5 udp_session = { 0 };
    struct netif iface = { 0 };

    reset ();
    execute ();
    assert (!tcp_calls && !sleeps && waits == 1);
    puts ("PASS no sessions: no timer");

    reset ();
    current_task = (HevTask *)&caller_token;
    WRITE_ONCE (run, 1);
    for (int i = 0; i < 10000; i++)
        lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (!clock_reads && !wakeups);

    now_ms = 100;
    tcp_active_pcbs = &test_pcb;
    tcp_fast_active = 1;
    lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (clock_reads == 1 && wakeups == 1);
    now_ms = 200;
    for (int i = 0; i < 10000; i++)
        lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (clock_reads == 1 && wakeups == 1);
    assert (deadlines[0].due == 350 && deadlines[1].due == 350);

    /* A new ND6 entry or fragment still arms its own timer during traffic. */
    ip4_pending = ip6_pending = 1;
    neighbor_cache[0].state = ND6_REACHABLE;
    lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (clock_reads == 2 && wakeups == 2);
    assert (deadlines[0].due == 350 && deadlines[1].due == 350);
    assert (deadlines[2].due == 1200 && deadlines[3].due == 1200 &&
            deadlines[4].due == 1200);
    ip4_pending = ip6_pending = 0;
    neighbor_cache[0].state = ND6_NO_ENTRY;
    lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (clock_reads == 2 && wakeups == 3);
    assert (!deadlines[2].due && !deadlines[3].due && !deadlines[4].due);
    WRITE_ONCE (run, 0);
    lwip_timer_update (LWIP_TIMER_UNSAMPLED);
    assert (clock_reads == 2 && wakeups == 3);
    puts ("PASS 20000 stable updates read no clock; new deadlines share one sample per update");

    reset ();
    hev_list_add_tail (&session_set, &udp_node);
    session_count = 1;
    execute ();
    assert (!tcp_calls && !sleeps && waits == 1);
    puts ("PASS UDP-only: zero TCP callbacks during 60 seconds");

    for (int mixed = 0; mixed < 2; mixed++) {
        reset ();
        session_count = mixed + 1;
        tcp_active_pcbs = &test_pcb;
        stop_ms = 1001;
        execute ();
        assert (!tcp_calls && slow_calls == 2 && sleeps == 3 && !ip4_calls && !ip6_calls && !nd_calls);
    }
    puts ("PASS idle TCP and mixed TCP/UDP: no fast callbacks, slow clock remains 500ms");

    for (int pending = 0; pending < 3; pending++) {
        reset ();
        tcp_active_pcbs = &test_pcb;
        tcp_fast_active = 1;
        if (pending == 0) test_pcb.flags = TF_ACK_DELAY;
        if (pending == 1) test_pcb.flags = TF_CLOSEPEND;
        if (pending == 2) test_pcb.refused_data = (struct pbuf *)&udp_node;
        stop_ms = 1001;
        execute ();
        assert (tcp_calls == 4 && slow_calls == 2 && first_fast_ms == 250);
    }
    puts ("PASS delayed ACK, pending FIN and refused data retain 250ms retries");

    reset ();
    tcp_active_pcbs = &test_pcb;
    test_pcb.flags = TF_ACK_DELAY;
    tcp_fast_active = clear_fast = 1;
    stop_ms = 60001;
    execute ();
    assert (tcp_calls == 1 && slow_calls == 120 && sleeps == 121);
    puts ("PASS 60s TCP idle after ACK: 1 fast + 120 slow callbacks; baseline 240 fast + 120 slow");

    reset ();
    tcp_active_pcbs = &test_pcb;
    slow_creates_fast = clear_fast = 1;
    stop_ms = 1001;
    execute ();
    assert (tcp_calls == 1 && slow_calls == 2 && first_fast_ms == 500);
    puts ("PASS slow timer can arm new fast work without any input packet");

    reset ();
    tcp_active_pcbs = &test_pcb;
    WRITE_ONCE (run, 1);
    current_task = (HevTask *)&caller_token;
    now_ms = 1000;
    lwip_timer_update (now_ms);
    assert (!deadlines[0].due && deadlines[1].due == 1250);
    now_ms = 1100;
    test_pcb.flags = TF_CLOSEPEND;
    hev_socks5_tunnel_check_tcp_timer (&test_pcb);
    assert (deadlines[0].due == 1350 && deadlines[1].due == 1250);
    assert (wakeups == 2);
    now_ms = 1200;
    hev_socks5_tunnel_check_tcp_timer (&test_pcb);
    assert (deadlines[0].due == 1350 && deadlines[1].due == 1250);
    assert (wakeups == 2);
    WRITE_ONCE (run, 0);
    lwip_timer_update (now_ms);
    puts ("PASS application-side FIN arms fast clock once without moving slow deadline");

    reset ();
    session_count = 1;
    events[0].at = 100; events[0].tcp_active = 1;
    events[1].at = 150; events[1].tcp_active = 1;
    events[2].at = 200; events[2].tcp_active = 1;
    events[3].at = 1200; events[3].tcp_active = 0;
    event_count = 4;
    execute ();
    assert (tcp_calls == 1 && slow_calls == 2 && first_fast_ms == 350 && event_index == 4 && waits == 2);
    puts ("PASS UDP -> TCP -> UDP, repeated early wakeups, last TCP disarmed");

    reset ();
    tcp_tw_pcbs = &test_pcb;
    stop_ms = 1001;
    execute ();
    assert (!tcp_calls && slow_calls == 2);
    puts ("PASS TIME_WAIT retains 500ms slow clock, no fast callbacks");

    reset ();
    ip4_pending = ip6_pending = clear_maintenance = 1;
    neighbor_cache[0].state = ND6_REACHABLE;
    execute ();
    assert (!tcp_calls && ip4_calls == 1 && ip6_calls == 1 && nd_calls == 1);
    assert (sleeps == 1 && last_sleep == 1000 && waits == 1);
    puts ("PASS IP4/IP6 reassembly and ND6: independent 1000ms deadline, then disarmed");

    reset ();
    netif_list = &iface;
    iface.ip6_addr_state[0] = IP6_ADDR_TENTATIVE;
    assert (lwip_nd6_pending ());
    iface.ip6_addr_state[0] = IP6_ADDR_INVALID;
    assert (!lwip_nd6_pending ());
#if LWIP_IPV6_ADDRESS_LIFETIMES
    iface.ip6_addr_state[0] = IP6_ADDR_PREFERRED;
    netif_ip6_addr_set_valid_life (&iface, 0, IP6_ADDR_LIFE_INFINITE);
    netif_ip6_addr_set_pref_life (&iface, 0, IP6_ADDR_LIFE_INFINITE);
    assert (!lwip_nd6_pending ());
    netif_ip6_addr_set_pref_life (&iface, 0, 30);
    assert (lwip_nd6_pending ());
#endif
    netif_list = NULL;
    puts ("PASS IPv6 DAD is maintenance work without sessions");

    reset ();
    udp_session.timeout = 60000;
    assert (hev_socks5_task_io_yielder (HEV_TASK_WAITIO, &udp_session) == -1);
    assert (last_sleep == 60000 && sleeps == 1 && !tcp_calls);
    puts ("PASS actual UDP I/O yielder uses its 60000ms expiry deadline");

    reset ();
    tcp_active_pcbs = &test_pcb;
    stop_ms = 100;
    execute ();
    assert (tcp_calls == 0 && sleeps == 1);
    lwip_timer_update (now_ms);
    for (size_t i = 0; i < sizeof (deadlines) / sizeof (deadlines[0]); i++)
        assert (deadlines[i].due == 0);
    puts ("PASS shutdown interrupts armed timer and clears deadlines");
    return 0;
}
