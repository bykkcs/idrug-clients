//! Monitoring policy: current data-path proof is distinct from a diagnostic loss.
use super::probe::MonitoringReport;
use serde::Serialize;
use std::time::{Duration, Instant};

pub(super) const NORMAL_INTERVAL: Duration = Duration::from_secs(12);
pub(super) const CONFIRM_INTERVAL: Duration = Duration::from_secs(1);
pub(super) const GRACE_CONFIRM_INTERVAL: Duration = Duration::from_secs(3);
pub(super) const STARTUP_GRACE: Duration = Duration::from_secs(35);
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

pub(super) struct Policy {
    failed_data_paths: u8,
    diagnostic_episode: bool,
    grace_duration: Option<Duration>,
    grace_until: Option<Instant>,
    steady_failure_threshold: u8,
}

impl Default for Policy {
    fn default() -> Self {
        Self {
            failed_data_paths: 0,
            diagnostic_episode: false,
            grace_duration: None,
            grace_until: None,
            steady_failure_threshold: 2,
        }
    }
}

impl Policy {
    pub fn with_startup_grace(grace: Duration) -> Self {
        Self {
            failed_data_paths: 0,
            diagnostic_episode: false,
            grace_duration: Some(grace),
            grace_until: Some(Instant::now() + grace),
            steady_failure_threshold: 3,
        }
    }

    pub fn observe(&mut self, report: &MonitoringReport) -> Decision {
        if report.complete() {
            self.failed_data_paths = 0;
            self.diagnostic_episode = false;
            return Decision {
                state: HealthState::Healthy,
                reconnect: false,
                retry_after: NORMAL_INTERVAL,
            };
        }
        let first_failure = !self.diagnostic_episode;
        self.diagnostic_episode = true;
        if report.fresh_tun_working() {
            self.failed_data_paths = 0;
            return Decision {
                state: HealthState::Degraded,
                reconnect: false,
                retry_after: if first_failure {
                    CONFIRM_INTERVAL
                } else {
                    NORMAL_INTERVAL
                },
            };
        }
        self.failed_data_paths = self.failed_data_paths.saturating_add(1);
        let in_grace = self.grace_until.is_some_and(|until| Instant::now() < until);
        let threshold = if in_grace {
            4
        } else {
            self.steady_failure_threshold
        };
        let retry_after = if in_grace {
            GRACE_CONFIRM_INTERVAL
        } else {
            CONFIRM_INTERVAL
        };
        Decision {
            state: HealthState::Checking,
            reconnect: self.failed_data_paths >= threshold,
            retry_after,
        }
    }

    pub fn reset_after_resume(&mut self) {
        self.failed_data_paths = 0;
        self.diagnostic_episode = false;
        if let Some(grace) = self.grace_duration {
            self.grace_until = Some(Instant::now() + grace);
        }
    }
}

/// Only the wait itself is measured. A slow previous health check cannot be
/// mistaken for suspend/resume by contributing its execution time here.
pub(super) fn delayed_wake(wait_elapsed: Duration, planned_wait: Duration) -> bool {
    wait_elapsed.saturating_sub(planned_wait) > RESUME_LAG
}
