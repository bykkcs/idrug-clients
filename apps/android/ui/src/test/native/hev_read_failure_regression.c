/* Reuse the deterministic HEV scheduler while exercising the real TUN reader
 * and production packet loop. Fault injection only replaces allocation/I/O. */
#define main timer_regression_main
#include "hev_timer_regression.c"
#undef main

static struct pbuf packet;
static unsigned char payload[1500];
static unsigned int allocations, reads, frees, packets, attached, detached;
static int mode, allocated;

unsigned int hev_config_get_tunnel_mtu (void) { return sizeof (payload); }
int hev_tunnel_add_task (int fd, HevTask *task)
{ (void) fd; (void) task; attached++; return 0; }
void hev_tunnel_del_task (int fd, HevTask *task)
{ (void) fd; (void) task; detached++; }

struct pbuf *
pbuf_alloc (pbuf_layer layer, u16_t length, pbuf_type type)
{
    (void) layer; (void) type;
    assert (!allocated && length == sizeof (payload));
    allocations++;
    /* Bound the old busy loop so the baseline demonstration cannot hang. */
    if (allocations == 100000)
        WRITE_ONCE (run, 0);
    if (mode == 0 || (mode == 3 && allocations <= 3) || mode == 4 ||
        (mode == 5 && (allocations <= 3 || allocations == 5))) {
        if (mode == 4) WRITE_ONCE (run, 0);
        return NULL;
    }
    memset (&packet, 0, sizeof (packet));
    packet.payload = payload;
    packet.len = packet.tot_len = length;
    allocated = 1;
    return &packet;
}

u8_t pbuf_free (struct pbuf *p)
{
    assert (p == &packet && allocated);
    allocated = 0;
    frees++;
    return 1;
}

ssize_t
hev_task_io_read (int fd, void *buffer, size_t count,
                  HevTaskIOYielder yielder, void *data)
{
    (void) fd; (void) yielder; (void) data;
    assert (buffer == payload && count == sizeof (payload));
    reads++;
    if (mode == 1) return 0; /* persistent EOF */
    if (mode == 2) { errno = EBADF; return -1; }
    memset (buffer, 0x5a, 64);
    return 64;
}

static err_t consume (struct pbuf *p, struct netif *iface)
{
    (void) iface;
    assert (p->tot_len == 64 && ((unsigned char *)p->payload)[63] == 0x5a);
    packets++;
    pbuf_free (p);
    if ((mode != 5 && mode != 6) || (mode == 5 && packets == 2) ||
        (mode == 6 && packets == 256))
        WRITE_ONCE (run, 0);
    return ERR_OK;
}

int main (int argc, char **argv)
{
    struct netif iface = { 0 };
    int baseline = argc == 2 && !strcmp (argv[1], "--baseline");
    iface.input = consume;
    netif = &iface;
    for (mode = 0; mode <= 6; mode++) {
        reset ();
        stop_ms = 1000;
        allocations = reads = frees = packets = attached = detached = 0;
        stat_tx_bytes = stat_tx_packets = 0;
        WRITE_ONCE (run, 1);
        lwip_io_task_entry (NULL);
        size_t tx, bytes;
        hev_socks5_tunnel_stats (&tx, &bytes, NULL, NULL);
        assert (tx == packets && bytes == packets * 64);
        assert (attached == 1 && detached == 1 && !allocated);
        if (mode < 3) {
            if (baseline) {
                assert (allocations == 100000 && sleeps == 0 && now_ms == 0);
                printf ("BASELINE fault %d: 100000 retries, zero scheduler yields (guard stopped spin)\n", mode);
            } else {
                assert (allocations <= 14 && sleeps == allocations && now_ms == 1000);
                printf ("PASS fault %d: %u retries in simulated 1s, every failure yields\n", mode, allocations);
            }
            assert (!packets && !stat_tx_bytes && !stat_tx_packets);
            assert (mode == 0 ? reads == 0 && frees == 0 : reads == frees);
        } else if (mode == 3) {
            assert (allocations == 4 && packets == 1 && reads == 1 && frees == 1);
            assert (stat_tx_bytes == 64 && stat_tx_packets == 1);
            assert (baseline ? sleeps == 0 : sleeps == 3 && now_ms == 70);
            puts ("PASS allocation recovery: first available packet delivered unchanged");
        } else if (mode == 4) {
            assert (allocations == 1 && sleeps == 0);
            puts ("PASS cancellation: no retry/sleep after stop");
        } else if (mode == 5) {
            assert (allocations == 6 && reads == 2 && frees == 2 && packets == 2);
            assert (baseline ? sleeps == 0 : sleeps == 4 && now_ms == 80);
            puts ("PASS successful packet resets exponential backoff");
        } else {
            assert (allocations == 256 && reads == 256 && frees == 256 && packets == 256);
            assert (!sleeps && !now_ms && stat_tx_bytes == 16384);
            puts ("PASS 256 normal packets: no added sleep and exact byte accounting");
        }
    }
    return 0;
}
