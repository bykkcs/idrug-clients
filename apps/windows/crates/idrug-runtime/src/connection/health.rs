//! Monitoring policy: current data-path proof is distinct from a diagnostic loss.
use super::probe::MonitoringReport;
use serde::Serialize;
use std::time::Duration;

pub(super) const NORMAL_INTERVAL: Duration = Duration::from_secs(12);
pub(super) const CONFIRM_INTERVAL: Duration = Duration::from_secs(1);
const RESUME_LAG: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HealthState {
    #[default]
    Unknown,
    Healthy,
    Degraded,
    Checking,
    Stale,
}

#[derive(Clone, Debug, Serialize)]
pub struct HealthIssue {
    pub stage: String,
    pub error: String,
}

/// `checked_at` describes this sample. `last_success` is historical information,
/// never a replacement for missing current-cycle evidence.
#[derive(Clone, Debug, Default, Serialize)]
pub struct Health {
    pub state: HealthState,
    pub checked_at_unix_ms: Option<u64>,
    pub last_success_unix_ms: Option<u64>,
    pub issues: Vec<HealthIssue>,
}

impl Health {
    pub fn summary(&self) -> Option<&'static str> {
        match self.state {
            HealthState::Unknown | HealthState::Healthy => None,
            HealthState::Degraded => Some("Есть задержки проверки связи"),
            HealthState::Checking => Some("Повторно проверяем соединение"),
            HealthState::Stale => Some("Проверяем связь после паузы"),
        }
    }
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Decision {
    pub state: HealthState,
    pub reconnect: bool,
    pub retry_after: Duration,
}

#[derive(Default)]
pub(super) struct Policy {
    failed_local_checks: u8,
    diagnostic_episode: bool,
}

impl Policy {
    pub fn observe(&mut self, report: &MonitoringReport) -> Decision {
        if report.complete() {
            self.failed_local_checks = 0;
            self.diagnostic_episode = false;
            return Decision {
                state: HealthState::Healthy,
                reconnect: false,
                retry_after: NORMAL_INTERVAL,
            };
        }
        let first_failure = !self.diagnostic_episode;
        self.diagnostic_episode = true;
        if !report.local_check_failed() {
            self.failed_local_checks = 0;
            return Decision {
                state: if report.fresh_tun_working() {
                    HealthState::Degraded
                } else {
                    HealthState::Checking
                },
                reconnect: false,
                retry_after: if first_failure {
                    CONFIRM_INTERVAL
                } else {
                    NORMAL_INTERVAL
                },
            };
        }
        self.failed_local_checks = self.failed_local_checks.saturating_add(1);
        Decision {
            state: HealthState::Checking,
            reconnect: self.failed_local_checks >= 2,
            retry_after: CONFIRM_INTERVAL,
        }
    }

    pub fn reset_after_resume(&mut self) {
        self.failed_local_checks = 0;
        self.diagnostic_episode = false;
    }
}

/// Only the wait itself is measured. A slow previous health check cannot be
/// mistaken for suspend/resume by contributing its execution time here.
pub(super) fn delayed_wake(wait_elapsed: Duration, planned_wait: Duration) -> bool {
    wait_elapsed.saturating_sub(planned_wait) > RESUME_LAG
}

/// Recreate the local profile worker once per sustained, complete outage.
/// A slow check, isolated DNS loss, or a functioning TUN is not sufficient.
/// The TUN, WFP bindings, and other apps remain in place during this repair.
#[cfg(any(windows, test))]
#[derive(Default)]
pub(super) struct WorkerRecovery {
    failures: u8,
    tried: bool,
}

#[cfg(any(windows, test))]
impl WorkerRecovery {
    pub fn observe(&mut self, report: &MonitoringReport) -> bool {
        if report.complete() {
            *self = Self::default();
            return false;
        }
        let ev = &report.evidence;
        let unavailable = ev.adapter
            && ev.route
            && !ev.proxy_https
            && !ev.https_v4
            && !ev.dns_udp_v4
            && report.failures.iter().any(|f| f.stage == "proxy_dns_udp")
            && report.failures.iter().any(|f| f.stage == "proxy_https")
            && !report.local_check_failed();
        if !unavailable {
            self.failures = 0;
            return false;
        }
        self.failures = self.failures.saturating_add(1);
        if self.failures >= 3 && !self.tried {
            self.tried = true;
            return true;
        }
        false
    }
}

#[cfg(any(windows, test))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum PathChange {
    Unchanged,
    Pending,
    Confirmed,
}

/// Missing routes during DHCP renewal do not prove a new route exists.
/// The caller still monitors process, local routes and traffic in that case.
#[cfg(any(windows, test))]
pub(super) fn path_change<T: Eq>(
    original: &T,
    pending: &mut Option<T>,
    observation: Option<T>,
) -> PathChange {
    let Some(value) = observation.filter(|value| value != original) else {
        *pending = None;
        return PathChange::Unchanged;
    };
    if pending.as_ref() == Some(&value) {
        return PathChange::Confirmed;
    }
    *pending = Some(value);
    PathChange::Pending
}
