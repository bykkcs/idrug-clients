/*
 ============================================================================
 Name        : hev-socks5-session-tcp.c
 Author      : hev <r@hev.cc>
 Copyright   : Copyright (c) 2017 - 2023 hev
 Description : Socks5 Session TCP
 ============================================================================
 */

#include <errno.h>
#include <stdint.h>
#include <string.h>

#include <lwip/tcp.h>

#include <hev-task.h>
#include <hev-task-io.h>
#include <hev-task-io-socket.h>
#include <hev-task-mutex.h>
#include <hev-memory-allocator.h>
#include <hev-socks5-misc.h>

#include "hev-utils.h"
#include "hev-config.h"
#include "hev-logger.h"
#include "hev-config-const.h"
#include "hev-socks5-tunnel.h"

#include "hev-socks5-session-tcp.h"

static int
task_io_yielder (HevTaskYieldType type, void *data)
{
    HevSocks5Session *self = data;
    HevListNode *node;
    int res;

    res = hev_socks5_task_io_yielder (type, data);
    node = hev_socks5_session_get_node (self);
    hev_socks5_tunnel_update_session (node);

    return res;
}

static int
tcp_splice_f (HevSocks5SessionTCP *self)
{
    struct iovec iov[64];
    struct pbuf *p;
    int iovc = 0;
    int res = 1;

    if (self->queue) {
        for (p = self->queue; p && (iovc < 64); p = p->next, iovc++) {
            iov[iovc].iov_base = p->payload;
            iov[iovc].iov_len = p->len;
        }
    } else if (self->pcb_eof) {
        res = -1;
    } else {
        res = 0;
    }

    if (iovc) {
        ssize_t s = writev (HEV_SOCKS5 (self)->fd, iov, iovc);
        if (0 >= s) {
            if ((0 > s) && (EAGAIN == errno))
                res = 0;
            else
                res = -1;
        } else {
            hev_task_mutex_lock (self->mutex);
            /* writev can span multiple pbufs beyond the u16_t APIs. */
            while (s > 0) {
                u16_t len = (u16_t)LWIP_MIN ((size_t)s, (size_t)UINT16_MAX);
                self->queue = pbuf_free_header (self->queue, len);
                if (self->pcb)
                    tcp_recved (self->pcb, len);
                s -= len;
            }
            hev_socks5_tunnel_check_tcp_timer (self->pcb);
            hev_task_mutex_unlock (self->mutex);
            res = 1;
        }
    } else if (res < 0) {
        shutdown (HEV_SOCKS5 (self)->fd, SHUT_WR);
    }

    return res;
}

static int
tcp_splice_b (HevSocks5SessionTCP *self)
{
    struct iovec iov[2];
    err_t err = ERR_OK;
    int res = 0, iovc;

    /* Pending bytes and accepted zero-copy bytes share this bounded ring.
     * Only ACKs release storage; never read over an unaccepted tail. */
    iovc = hev_ring_buffer_reading (self->buffer, iov);
    iovc = (!iovc && !self->upstream_eof)
               ? hev_ring_buffer_writing (self->buffer, iov)
               : 0;
    if (iovc) {
        ssize_t s = readv (HEV_SOCKS5 (self)->fd, iov, iovc);
        if (s == 0) {
            self->upstream_eof = 1;
        } else if (s < 0) {
            if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                hev_socks5_session_terminate (HEV_SOCKS5_SESSION (self));
                return -1;
            }
        } else {
            hev_ring_buffer_write_finish (self->buffer, (size_t)s);
        }
    }

    hev_task_mutex_lock (self->mutex);
    if (self->pcb) {
        while (hev_ring_buffer_reading (self->buffer, iov)) {
            size_t len = iov[0].iov_len;
            size_t capacity = tcp_sndbuf (self->pcb);
            size_t queue_limit = LWIP_MIN (TCP_SND_QUEUELEN,
                                          TCP_SNDQUEUELEN_OVERFLOW);
            size_t queued = tcp_sndqueuelen (self->pcb);
            size_t mss = LWIP_MIN (self->pcb->mss,
                                  self->pcb->snd_wnd_max / 2);
            size_t queue_capacity;

            if (!mss)
                mss = self->pcb->mss;
#if LWIP_TCP_TIMESTAMPS
            if (self->pcb->flags & TF_TIMESTAMP)
                mss = mss > 12 ? mss - 12 : 1;
#endif
            /* Pinned lwIP needs at most two pbufs per new zero-copy
             * segment. Reserve one more for extending an unsent segment. */
            queue_capacity = queued + 1 < queue_limit
                                 ? ((queue_limit - queued - 1) / 2) * mss
                                 : 0;
            len = LWIP_MIN (len, capacity);
            len = LWIP_MIN (len, (size_t)UINT16_MAX);
            len = LWIP_MIN (len, queue_capacity);
            if (!len)
                break;

            err = tcp_write (self->pcb, iov[0].iov_base, (u16_t)len, 0);
            if (err != ERR_OK)
                break;
            hev_ring_buffer_read_finish (self->buffer, len);
            self->output_pending = 1;
            res = 1;
        }
        if (err == ERR_MEM)
            err = ERR_OK; /* ACK or poll wakes this task to retry. */
        if (err == ERR_OK && self->output_pending) {
            err = tcp_output (self->pcb);
            if (err == ERR_OK)
                self->output_pending = 0;
            else if (err == ERR_MEM || err == ERR_BUF || err == ERR_WOULDBLOCK)
                err = ERR_OK;
        }
        if (err == ERR_OK && self->upstream_eof == 1 &&
            !hev_ring_buffer_reading (self->buffer, iov) &&
            !self->output_pending) {
            err = tcp_shutdown (self->pcb, 0, 1);
            if (err == ERR_OK) {
                self->upstream_eof = 2;
                res = -1;
            } else if (err == ERR_MEM)
                err = ERR_OK;
        }
    } else {
        res = -1;
    }
    hev_socks5_tunnel_check_tcp_timer (self->pcb);
    hev_task_mutex_unlock (self->mutex);
    if (err != ERR_OK) {
        LOG_I ("%p tcp forwarding error %d", self, err);
        hev_socks5_session_terminate (HEV_SOCKS5_SESSION (self));
        res = -1;
    }

    return res;
}

static err_t
tcp_recv_handler (void *arg, struct tcp_pcb *pcb, struct pbuf *p, err_t err)
{
    HevSocks5SessionTCP *self = arg;

    if (p) {
        if (self->queue)
            pbuf_cat (self->queue, p);
        else
            self->queue = p;
    } else {
        self->pcb_eof = 1;
    }

    hev_task_wakeup (self->data.task);
    return ERR_OK;
}

static err_t
tcp_sent_handler (void *arg, struct tcp_pcb *pcb, u16_t len)
{
    HevSocks5SessionTCP *self = arg;

    hev_ring_buffer_read_release (self->buffer, len);
    hev_task_wakeup (self->data.task);

    return ERR_OK;
}

static void
tcp_err_handler (void *arg, err_t err)
{
    HevSocks5SessionTCP *self = arg;

    self->pcb = NULL;
    hev_socks5_session_terminate (HEV_SOCKS5_SESSION (self));
}

static err_t
tcp_poll_handler (void *arg, struct tcp_pcb *pcb)
{
    HevSocks5SessionTCP *self = arg;
    struct iovec iov[2];

    /* Allocation can recover without an ACK (including the first write). */
    if (self->buffer && (self->upstream_eof == 1 || self->output_pending ||
                        hev_ring_buffer_reading (self->buffer, iov)))
        hev_task_wakeup (self->data.task);
    return ERR_OK;
}

/* Called with the lwIP mutex held, before stack-backed zero-copy storage
 * leaves scope, including forced termination with outstanding data. */
static void
tcp_detach (HevSocks5SessionTCP *self)
{
    if (!self->pcb)
        return;
    tcp_recv (self->pcb, NULL);
    tcp_sent (self->pcb, NULL);
    tcp_err (self->pcb, NULL);
    tcp_poll (self->pcb, NULL, 0);
    tcp_arg (self->pcb, NULL);
    tcp_abort (self->pcb);
    self->pcb = NULL;
}

HevSocks5SessionTCP *
hev_socks5_session_tcp_new (struct tcp_pcb *pcb, HevTaskMutex *mutex)
{
    HevSocks5SessionTCP *self;
    int res;

    self = hev_malloc0 (sizeof (HevSocks5SessionTCP));
    if (!self)
        return NULL;

    res = hev_socks5_session_tcp_construct (self, pcb, mutex);
    if (res < 0) {
        hev_free (self);
        return NULL;
    }

    LOG_D ("%p socks5 session tcp new", self);

    return self;
}

static void
hev_socks5_session_tcp_splice (HevSocks5Session *base)
{
    HevSocks5SessionTCP *self = HEV_SOCKS5_SESSION_TCP (base);
    int tcp_buffer_size;
    int res_f = 1;
    int res_b = 1;

    LOG_D ("%p socks5 session tcp splice", self);

    if (!self->pcb)
        return;

    tcp_buffer_size = hev_config_get_misc_tcp_buffer_size ();
    if (tcp_buffer_size <= 0)
        return;
    self->buffer = hev_ring_buffer_alloca ((size_t)tcp_buffer_size);
    if (!self->buffer)
        return;

    for (;;) {
        HevTaskYieldType type;

        if (res_f >= 0)
            res_f = tcp_splice_f (self);
        if (res_b >= 0)
            res_b = tcp_splice_b (self);

        if (res_f > 0 || res_b > 0)
            type = HEV_TASK_YIELD;
        else if ((res_f & res_b) == 0)
            type = HEV_TASK_WAITIO;
        else
            break;

        if (task_io_yielder (type, base) < 0)
            break;
    }

    while (self->pcb) {
        if (hev_ring_buffer_get_use_size (self->buffer) == 0)
            break;

        if (task_io_yielder (HEV_TASK_WAITIO, base) < 0)
            break;
    }

    hev_task_mutex_lock (self->mutex);
    tcp_detach (self);
    self->buffer = NULL;
    hev_task_mutex_unlock (self->mutex);
}

static HevTask *
hev_socks5_session_tcp_get_task (HevSocks5Session *base)
{
    HevSocks5SessionTCP *self = HEV_SOCKS5_SESSION_TCP (base);

    return self->data.task;
}

static void
hev_socks5_session_tcp_set_task (HevSocks5Session *base, HevTask *task)
{
    HevSocks5SessionTCP *self = HEV_SOCKS5_SESSION_TCP (base);

    self->data.task = task;
}

static HevListNode *
hev_socks5_session_tcp_get_node (HevSocks5Session *base)
{
    HevSocks5SessionTCP *self = HEV_SOCKS5_SESSION_TCP (base);

    return &self->data.node;
}

int
hev_socks5_session_tcp_construct (HevSocks5SessionTCP *self,
                                  struct tcp_pcb *pcb, HevTaskMutex *mutex)
{
    HevSocks5Addr addr;
    int res;

    res = hev_socks5_addr_from_lwip (&addr, &pcb->local_ip, pcb->local_port);
    if (res < 0)
        return -1;

    res = hev_socks5_client_tcp_construct (&self->base, &addr);
    if (res < 0)
        return -1;

    LOG_D ("%p socks5 session tcp construct", self);

    HEV_OBJECT (self)->klass = HEV_SOCKS5_SESSION_TCP_TYPE;

    tcp_arg (pcb, self);
    tcp_recv (pcb, tcp_recv_handler);
    tcp_sent (pcb, tcp_sent_handler);
    tcp_err (pcb, tcp_err_handler);
    tcp_poll (pcb, tcp_poll_handler, 2);

    self->pcb = pcb;
    self->mutex = mutex;
    self->data.self = self;

    return 0;
}

void
hev_socks5_session_tcp_destruct (HevObject *base)
{
    HevSocks5SessionTCP *self = HEV_SOCKS5_SESSION_TCP (base);

    LOG_D ("%p socks5 session tcp destruct", self);

    hev_task_mutex_lock (self->mutex);
    tcp_detach (self);

    if (self->queue)
        pbuf_free (self->queue);
    hev_task_mutex_unlock (self->mutex);

    HEV_SOCKS5_CLIENT_TCP_TYPE->destruct (base);
}

static void *
hev_socks5_session_tcp_iface (HevObject *base, void *type)
{
    if (type == HEV_SOCKS5_SESSION_TYPE) {
        HevSocks5SessionTCPClass *klass = HEV_OBJECT_GET_CLASS (base);
        return &klass->session;
    }

    return HEV_SOCKS5_CLIENT_TCP_TYPE->iface (base, type);
}

HevObjectClass *
hev_socks5_session_tcp_class (void)
{
    static HevSocks5SessionTCPClass klass;
    HevSocks5SessionTCPClass *kptr = &klass;
    HevObjectClass *okptr = HEV_OBJECT_CLASS (kptr);

    if (!okptr->name) {
        HevSocks5Class *skptr;
        HevSocks5SessionIface *siptr;
        void *ptr;

        ptr = HEV_SOCKS5_CLIENT_TCP_TYPE;
        memcpy (kptr, ptr, sizeof (HevSocks5ClientTCPClass));

        okptr->name = "HevSocks5SessionTCP";
        okptr->destruct = hev_socks5_session_tcp_destruct;
        okptr->iface = hev_socks5_session_tcp_iface;

        skptr = HEV_SOCKS5_CLASS (kptr);
        skptr->binder = hev_socks5_session_bind;

        siptr = &kptr->session;
        siptr->splicer = hev_socks5_session_tcp_splice;
        siptr->get_task = hev_socks5_session_tcp_get_task;
        siptr->set_task = hev_socks5_session_tcp_set_task;
        siptr->get_node = hev_socks5_session_tcp_get_node;
    }

    return okptr;
}
