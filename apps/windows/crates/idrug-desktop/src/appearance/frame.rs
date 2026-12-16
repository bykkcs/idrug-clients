//! A single deadline per UI thread. Only moving widgets request it. Repainting
//! a stationary window needs neither a timer nor a subscription.
use iced::advanced::Shell;
use std::time::{Duration, Instant};

struct Clock {
    interval: Duration,
    deadline: Option<Instant>,
    sampled: Option<Instant>,
}

impl Clock {
    const fn new() -> Self {
        Self {
            interval: Duration::ZERO,
            deadline: None,
            sampled: None,
        }
    }

    fn next(&mut self, now: Instant, rate: impl FnOnce() -> Option<u32>) -> Instant {
        if self
            .sampled
            .is_none_or(|t| now.duration_since(t) >= Duration::from_secs(2))
        {
            let hz = rate().filter(|v| (24..=1000).contains(v)).unwrap_or(60);
            self.interval = Duration::from_secs_f64(1. / f64::from(hz.min(240)));
            self.sampled = Some(now);
        }
        let at = match self.deadline {
            Some(at) if at > now => return at,
            // Keep phase across ordinary wake-up jitter. After a stall, skip
            // missed deadlines instead of queueing a burst of catch-up frames.
            Some(at) if now - at < self.interval / 2 => at + self.interval,
            _ => now + self.interval,
        };
        self.deadline = Some(at);
        at
    }
}

pub(super) fn next<T>(shell: &mut Shell<'_, T>, now: Instant) {
    thread_local! {
        static CLOCK: std::cell::RefCell<Clock> = const { std::cell::RefCell::new(Clock::new()) };
    }
    shell.request_redraw_at(CLOCK.with_borrow_mut(|clock| clock.next(now, refresh_rate)));
}

#[cfg(not(windows))]
fn refresh_rate() -> Option<u32> {
    None
}

#[cfg(windows)]
fn refresh_rate() -> Option<u32> {
    use std::mem::size_of;
    use windows_sys::Win32::{
        Graphics::Gdi::{
            EnumDisplaySettingsW, GetMonitorInfoW, MonitorFromWindow, DEVMODEW,
            ENUM_CURRENT_SETTINGS, MONITORINFOEXW, MONITOR_DEFAULTTONEAREST,
        },
        UI::Input::KeyboardAndMouse::GetActiveWindow,
    };
    let mut info = MONITORINFOEXW::default();
    info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;
    let mut mode = DEVMODEW {
        dmSize: size_of::<DEVMODEW>() as u16,
        ..Default::default()
    };
    // SAFETY: the active HWND belongs to this UI thread. Both output buffers
    // have the declared sizes and stay live for the synchronous user32 calls.
    unsafe {
        let hwnd = GetActiveWindow();
        if hwnd.is_null() {
            return None;
        }
        let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
        if monitor.is_null() || GetMonitorInfoW(monitor, std::ptr::from_mut(&mut info).cast()) == 0
        {
            return None;
        }
        info.szDevice[info.szDevice.len() - 1] = 0;
        (EnumDisplaySettingsW(info.szDevice.as_ptr(), ENUM_CURRENT_SETTINGS, &mut mode) != 0)
            .then_some(mode.dmDisplayFrequency)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_deadline_for_all_controls_and_early_input_without_drift() {
        for hz in [30, 60, 90, 120, 144, 165, 240] {
            let mut clock = Clock::new();
            let start = Instant::now();
            let period = Duration::from_secs_f64(1. / f64::from(hz));
            let mut at = clock.next(start, || Some(hz));
            for frame in 1..=hz {
                assert_eq!(at, start + period * frame);
                assert_eq!(at, clock.next(at - period / 3, || unreachable!()));
                at = clock.next(at + Duration::from_micros(300), || unreachable!());
            }
        }
    }

    #[test]
    fn limits_unknown_rates_resamples_after_idle_and_skips_stalls() {
        let mut clock = Clock::new();
        let mut t = Instant::now();
        for (rate, expected) in [
            (None, 60),
            (Some(1), 60),
            (Some(360), 240),
            (Some(120), 120),
        ] {
            let period = Duration::from_secs_f64(1. / f64::from(expected));
            assert_eq!(clock.next(t, || rate), t + period);
            t += period * 10;
            assert_eq!(clock.next(t, || unreachable!()), t + period);
            t += Duration::from_secs(3);
        }
    }
}
