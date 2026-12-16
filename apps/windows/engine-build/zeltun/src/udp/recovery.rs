//! A SOCKS control connection can stay open after Xray loses the upstream UDP
//! association. Measure *replies* separately from the ordinary idle lifetime.
use std::sync::atomic::{AtomicI64, AtomicU32, Ordering};

const NEVER: i64 = -1;
const MIN_PACKETS: u32 = 4;
const MIN_SPAN_MS: i64 = 2_000;
const SILENCE_MS: i64 = 5_500;
const MAX_BACKOFF: u8 = 4;

pub(super) struct ReplyWatch {
    last_reply: AtomicI64,
    first_unanswered: AtomicI64,
    sent: AtomicU32,
    created: i64,
    backoff: u8,
}

impl ReplyWatch {
    pub fn new(now: i64, backoff: u8) -> Self {
        Self {
            last_reply: AtomicI64::new(NEVER),
            first_unanswered: AtomicI64::new(NEVER),
            sent: AtomicU32::new(0),
            created: now,
            backoff: backoff.min(MAX_BACKOFF),
        }
    }

    pub fn reply(&self, now: i64) {
        self.last_reply.store(now, Ordering::Release);
        self.sent.store(0, Ordering::Relaxed);
        self.first_unanswered.store(NEVER, Ordering::Release);
    }

    /// The packet reader is the sole writer on the outbound side. A concurrent
    /// reply can postpone recovery. It must never trigger a spurious renewal.
    pub fn outbound(&self, now: i64) -> Option<u8> {
        let reply = self.last_reply.load(Ordering::Acquire);
        // Do not infer a failure for a unidirectional protocol.
        if reply == NEVER && self.backoff == 0 {
            return None;
        }
        let first = self.first_unanswered.load(Ordering::Acquire);
        if first == NEVER {
            self.first_unanswered.store(now, Ordering::Release);
            self.sent.store(1, Ordering::Relaxed);
            return None;
        }
        let packets = self.sent.load(Ordering::Relaxed);
        if packets < MIN_PACKETS {
            self.sent.store(packets + 1, Ordering::Relaxed);
            return None;
        }
        let (start, backoff) = if reply == NEVER {
            (self.created, self.backoff)
        } else {
            (reply, 0)
        };
        if now.saturating_sub(first) < MIN_SPAN_MS
            || now.saturating_sub(start) < SILENCE_MS << backoff
            || self.last_reply.load(Ordering::Acquire) != reply
        {
            return None;
        }
        Some((backoff + 1).min(MAX_BACKOFF))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_way_and_sparse_flows_keep_their_socket() {
        let w = ReplyWatch::new(0, 0);
        for i in 1..100_000 {
            assert_eq!(w.outbound(i), None);
        }
        w.reply(100_000);
        for i in 190_000..191_000 {
            assert_eq!(w.outbound(i), None);
        }
        w.reply(191_000);
        for i in 0..4 {
            assert_eq!(w.outbound(300_000 + i * 1_000), None);
        }
    }

    #[test]
    fn eight_lost_replies_do_not_force_a_new_association() {
        let w = ReplyWatch::new(0, 0);
        w.reply(0);
        for i in 1..=9 {
            assert_eq!(w.outbound(i * 500), None);
        }
        w.reply(4_600);
        for i in 1..=10 {
            assert_eq!(w.outbound(4_600 + i * 500), None);
        }
        assert_eq!(w.outbound(10_100), Some(1));
    }

    #[test]
    fn repeated_loss_backs_off_until_a_reply_resets_the_timer() {
        for retry in 1..=5 {
            let w = ReplyWatch::new(1_000, retry);
            let delay = SILENCE_MS << retry.min(MAX_BACKOFF);
            for t in (1_000..1_000 + delay).step_by(100) {
                assert_eq!(w.outbound(t), None);
            }
            assert_eq!(
                w.outbound(1_000 + delay),
                Some((retry + 1).min(MAX_BACKOFF))
            );
            w.reply(2_000 + delay);
            for i in 0..=4 {
                assert_eq!(w.outbound(2_000 + delay + i * 500), None);
            }
            assert_eq!(w.outbound(2_000 + delay + SILENCE_MS), Some(1));
        }
    }
}
