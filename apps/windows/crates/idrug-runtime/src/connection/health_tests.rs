//! Independent regression sequences for the actual connection-health policy.
//! These are offline decision tests, not Windows TUN or Internet stability tests.
use super::{
    health::*,
    probe::{MonitoringReport, StageFailure},
    ConnectionError, Evidence, HealthState,
};
use std::time::Duration;

fn healthy() -> MonitoringReport {
    MonitoringReport {
        evidence: Evidence {
            proxy_https: true,
            adapter: true,
            route: true,
            dns_udp_v4: true,
            https_v4: true,
        },
        failures: vec![],
    }
}

fn diagnostic_dns_timeout() -> MonitoringReport {
    let mut report = healthy();
    report.failures.push(StageFailure {
        stage: "proxy_dns_udp",
        error: ConnectionError::Timeout,
    });
    report
}

fn tun_https_unavailable() -> MonitoringReport {
    let mut report = healthy();
    report.evidence.https_v4 = false;
    report.failures.push(StageFailure {
        stage: "tun_https_v4",
        error: ConnectionError::TunUnavailable,
    });
    report
}

#[test]
fn isolated_dns_probe_failure_does_not_request_tunnel_replacement() {
    let mut policy = Policy::default();
    let before = policy.observe(&healthy());
    assert_eq!(before.state, HealthState::Healthy);

    let report = diagnostic_dns_timeout();
    assert!(report.fresh_tun_working());
    assert!(
        !report.complete(),
        "a failed diagnostic is not fresh full proof"
    );
    let warning = policy.observe(&report);
    assert_eq!(warning.state, HealthState::Degraded);
    assert!(!warning.reconnect);
    assert_eq!(warning.retry_after, CONFIRM_INTERVAL);

    let recovered = policy.observe(&healthy());
    assert_eq!(recovered.state, HealthState::Healthy);
    assert!(!recovered.reconnect);
    assert_eq!(recovered.retry_after, NORMAL_INTERVAL);
}

#[test]
fn persistent_partial_degradation_has_only_one_fast_confirmation() {
    let mut policy = Policy::default();
    policy.observe(&healthy());
    for attempt in 0..10_000 {
        let decision = policy.observe(&diagnostic_dns_timeout());
        assert_eq!(decision.state, HealthState::Degraded);
        assert!(
            !decision.reconnect,
            "working TUN must not be restarted in a loop"
        );
        assert_eq!(
            decision.retry_after,
            if attempt == 0 {
                CONFIRM_INTERVAL
            } else {
                NORMAL_INTERVAL
            }
        );
    }
}

#[test]
fn healthy_recovery_starts_a_new_future_warning_episode() {
    let mut policy = Policy::default();
    for _ in 0..100 {
        assert_eq!(policy.observe(&healthy()).state, HealthState::Healthy);
        assert_eq!(
            policy.observe(&diagnostic_dns_timeout()).retry_after,
            CONFIRM_INTERVAL
        );
        assert_eq!(
            policy.observe(&diagnostic_dns_timeout()).retry_after,
            NORMAL_INTERVAL
        );
    }
}

#[test]
fn local_proxy_success_never_substitutes_for_fresh_tun_https() {
    let mut policy = Policy::default();
    let broken = tun_https_unavailable();
    assert!(broken.evidence.proxy_https);
    assert!(!broken.fresh_tun_working());
    let first = policy.observe(&broken);
    assert_eq!(first.state, HealthState::Checking);
    assert!(!first.reconnect);
    assert_eq!(first.retry_after, CONFIRM_INTERVAL);
    let confirmed = policy.observe(&broken);
    assert!(
        !confirmed.reconnect,
        "an external HTTPS timeout cannot justify rebuilding local routes"
    );
    assert_ne!(confirmed.state, HealthState::Healthy);
}

#[test]
fn missing_adapter_or_wrong_route_is_not_usable_tun_evidence() {
    for (adapter, route) in [(false, true), (true, false), (false, false)] {
        let mut report = healthy();
        report.evidence.adapter = adapter;
        report.evidence.route = route;
        report.failures.push(StageFailure {
            stage: "adapter_route",
            error: ConnectionError::TunUnavailable,
        });
        assert!(!report.fresh_tun_working());
        let decision = Policy::default().observe(&report);
        assert_ne!(decision.state, HealthState::Healthy);
        assert_ne!(decision.state, HealthState::Degraded);
    }
}

#[test]
fn stale_last_success_cannot_mask_current_tun_failure() {
    let mut policy = Policy::default();
    policy.observe(&healthy());
    let first = policy.observe(&tun_https_unavailable());
    assert_eq!(first.state, HealthState::Checking);
    assert!(!first.reconnect);
    let second = policy.observe(&tun_https_unavailable());
    assert!(!second.reconnect);
    assert_ne!(second.state, HealthState::Healthy);
}

fn route_unavailable() -> MonitoringReport {
    let mut report = healthy();
    report.evidence.route = false;
    report.failures.push(StageFailure {
        stage: "adapter_route",
        error: ConnectionError::TunUnavailable,
    });
    report
}

#[test]
fn successful_tun_between_failures_breaks_the_reconnect_streak() {
    let mut policy = Policy::default();
    assert!(!policy.observe(&route_unavailable()).reconnect);
    let partial = policy.observe(&diagnostic_dns_timeout());
    assert_eq!(partial.state, HealthState::Degraded);
    assert!(!partial.reconnect);
    let next_failure = policy.observe(&route_unavailable());
    assert_eq!(next_failure.state, HealthState::Checking);
    assert!(
        !next_failure.reconnect,
        "only consecutive data-path failures count"
    );
    assert!(policy.observe(&route_unavailable()).reconnect);
}

#[test]
fn current_failed_dns_evidence_does_not_become_healthy_from_https_alone() {
    let mut policy = Policy::default();
    let mut report = healthy();
    report.evidence.dns_udp_v4 = false;
    report.failures.push(StageFailure {
        stage: "tun_dns_udp_v4",
        error: ConnectionError::Timeout,
    });
    assert!(report.fresh_tun_working());
    assert!(!report.complete());
    let result = policy.observe(&report);
    assert_eq!(result.state, HealthState::Degraded);
    assert!(!result.reconnect);
}

#[test]
fn empty_or_incomplete_reports_never_produce_healthy_status() {
    let report = MonitoringReport {
        evidence: Evidence::default(),
        failures: vec![],
    };
    assert!(!report.complete());
    assert!(!report.fresh_tun_working());
    assert_ne!(
        Policy::default().observe(&report).state,
        HealthState::Healthy
    );
}

#[test]
fn resume_resets_pre_suspend_failure_confirmation() {
    let mut policy = Policy::default();
    assert!(!policy.observe(&route_unavailable()).reconnect);
    policy.reset_after_resume();
    let first_fresh_observation = policy.observe(&route_unavailable());
    assert_eq!(first_fresh_observation.state, HealthState::Checking);
    assert!(!first_fresh_observation.reconnect);
    assert!(policy.observe(&route_unavailable()).reconnect);
}

#[test]
fn delayed_wake_uses_only_the_scheduled_wait_not_previous_probe_work() {
    let resume_allowance = Duration::from_secs(10);
    for planned in [CONFIRM_INTERVAL, NORMAL_INTERVAL] {
        assert!(!delayed_wake(planned, planned));
        assert!(!delayed_wake(planned + resume_allowance, planned));
        assert!(delayed_wake(
            planned + resume_allowance + Duration::from_millis(1),
            planned
        ));
    }
    // A previous long probe cannot contaminate this API: only this wait enters.
    assert!(!delayed_wake(
        Duration::from_secs(12),
        Duration::from_secs(12)
    ));
}

#[test]
fn prolonged_mixed_telemetry_never_reuses_failure_as_full_success() {
    let mut random = 0x1d7a_6c0e_u64;
    let mut policy = Policy::default();
    let mut consecutive_path_failures = 0;
    for _ in 0..75_000 {
        random = random
            .wrapping_mul(6_364_136_223_846_793_005)
            .wrapping_add(1);
        let report = match (random >> 32) % 6 {
            0 | 1 => healthy(),
            2 | 3 => diagnostic_dns_timeout(),
            4 => tun_https_unavailable(),
            _ => route_unavailable(),
        };
        consecutive_path_failures = if report.evidence.adapter && report.evidence.route {
            0
        } else {
            consecutive_path_failures + 1
        };
        let decision = policy.observe(&report);
        assert_eq!(decision.state == HealthState::Healthy, report.complete());
        assert_eq!(decision.reconnect, consecutive_path_failures >= 2);
        assert!(decision.retry_after >= CONFIRM_INTERVAL);
        if decision.reconnect {
            // A real actor replaces the connection/policy after this decision.
            policy = Policy::default();
            consecutive_path_failures = 0;
        }
    }
}

#[test]
fn partial_sample_publishes_its_own_evidence_and_preserves_historical_success_time() {
    let (tx, _) = tokio::sync::watch::channel(super::Status {
        generation: 7,
        phase: super::Phase::Connected,
        health: super::Health {
            state: HealthState::Healthy,
            checked_at_unix_ms: Some(123),
            last_success_unix_ms: Some(123),
            issues: vec![],
        },
        evidence: Some(healthy().evidence),
        ..super::Status::default()
    });
    let mut report = diagnostic_dns_timeout();
    report.evidence.dns_udp_v4 = false;
    super::publish_monitor(&tx, 7, 0, report, HealthState::Degraded);
    let current = tx.borrow().clone();
    assert_eq!(current.phase, super::Phase::Connected);
    assert_eq!(current.health.state, HealthState::Degraded);
    assert_eq!(current.health.last_success_unix_ms, Some(123));
    assert!(current
        .health
        .checked_at_unix_ms
        .is_some_and(|value| value > 123));
    assert!(!current.evidence.unwrap().dns_udp_v4);
    assert_eq!(current.health.issues.len(), 1);
}

#[test]
fn complete_monitor_sample_refreshes_success_and_clears_old_diagnostic_issues() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, diagnostic_dns_timeout(), HealthState::Degraded);
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    let current = tx.borrow().clone();
    assert_eq!(current.phase, super::Phase::Connected);
    assert!(current.evidence.unwrap().complete());
    assert_eq!(
        current.health.last_success_unix_ms,
        current.health.checked_at_unix_ms
    );
    assert!(current.health.last_success_unix_ms.is_some());
    assert!(current.health.issues.is_empty());
}

#[test]
fn lost_local_route_is_not_published_as_connected_even_after_previous_success() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    super::publish_monitor(&tx, 7, 0, route_unavailable(), HealthState::Checking);
    let current = tx.borrow().clone();
    assert_eq!(current.phase, super::Phase::Verifying);
    assert_eq!(current.health.state, HealthState::Checking);
    assert!(!current.evidence.unwrap().route);
    assert!(current.error.is_some());
}

#[test]
fn generation_change_does_not_inherit_another_connections_success_time() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    super::publish_monitor(&tx, 8, 0, diagnostic_dns_timeout(), HealthState::Degraded);
    let current = tx.borrow().clone();
    assert_eq!(current.generation, 8);
    assert_eq!(current.health.last_success_unix_ms, None);
    assert_eq!(current.phase, super::Phase::Verifying);
    assert_eq!(current.health.state, HealthState::Checking);
}

#[test]
fn detected_resume_invalidates_current_proof_without_forging_a_new_success() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    let previous_success = tx.borrow().health.last_success_unix_ms;
    super::publish_stale(&tx, 7, 0);
    let stale = tx.borrow().clone();
    assert_eq!(stale.phase, super::Phase::Verifying);
    assert_eq!(stale.health.state, HealthState::Stale);
    assert!(stale.evidence.is_none());
    assert_eq!(stale.health.last_success_unix_ms, previous_success);
}

#[test]
fn caller_cannot_forge_healthy_status_from_a_failed_partial_sample() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    // The evidence booleans alone are complete, but this cycle's DNS stage failed.
    super::publish_monitor(&tx, 7, 0, diagnostic_dns_timeout(), HealthState::Healthy);
    let current = tx.borrow().clone();
    assert_eq!(current.phase, super::Phase::Connected);
    assert_eq!(current.health.state, HealthState::Checking);
    assert!(!current.health.issues.is_empty());
}

#[test]
fn local_activation_waits_for_real_traffic_before_publishing_success() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    let local_only = Evidence {
        adapter: true,
        route: true,
        ..Evidence::default()
    };
    super::publish(
        &tx,
        1,
        super::Phase::Verifying,
        0,
        None,
        Some(local_only.clone()),
    );
    assert_eq!(tx.borrow().phase, super::Phase::Verifying);
    assert_eq!(tx.borrow().health.last_success_unix_ms, None);
    assert_eq!(tx.borrow().health.state, HealthState::Unknown);
    let mut policy = Policy::default();
    for _ in 0..4 {
        let report = MonitoringReport {
            evidence: local_only.clone(),
            failures: vec![StageFailure {
                stage: "tun_dns_udp_v4",
                error: ConnectionError::Timeout,
            }],
        };
        let decision = policy.observe(&report);
        assert!(!decision.reconnect);
        super::publish_monitor(&tx, 1, 0, report, decision.state);
        assert_eq!(tx.borrow().phase, super::Phase::Verifying);
        assert_eq!(tx.borrow().health.last_success_unix_ms, None);
        assert_eq!(tx.borrow().health.state, HealthState::Checking);
    }
    super::publish_monitor(&tx, 1, 0, healthy(), HealthState::Healthy);
    assert!(tx.borrow().health.last_success_unix_ms.is_some());
    assert!(tx.borrow().traffic_ready());
}

#[test]
fn monitor_deadline_without_route_failure_cannot_restart_an_owned_tunnel() {
    let mut policy = Policy::default();
    let report = MonitoringReport {
        evidence: Evidence::default(),
        failures: vec![StageFailure {
            stage: "monitor_deadline",
            error: ConnectionError::Timeout,
        }],
    };
    for _ in 0..3 {
        assert!(!policy.observe(&report).reconnect);
    }
}

#[test]
fn full_outage_retries_one_worker_per_episode_without_releasing_routes() {
    let mut recovery = WorkerRecovery::default();
    let mut lost = diagnostic_dns_timeout();
    lost.evidence.proxy_https = false;
    lost.evidence.https_v4 = false;
    lost.evidence.dns_udp_v4 = false;
    lost.failures.push(StageFailure {
        stage: "proxy_https",
        error: ConnectionError::Timeout,
    });
    for _ in 0..2 {
        assert!(!recovery.observe(&lost));
        assert!(!recovery.observe(&lost));
        assert!(recovery.observe(&lost));
        for _ in 0..100 {
            assert!(!recovery.observe(&lost));
        }
        assert!(!recovery.observe(&healthy()));
    }
    for _ in 0..100 {
        assert!(!recovery.observe(&diagnostic_dns_timeout()));
        assert!(!recovery.observe(&tun_https_unavailable()));
        assert!(!recovery.observe(&route_unavailable()));
    }
}

#[test]
fn late_udp_failure_cannot_enable_a_success_toast() {
    let (tx, _) = tokio::sync::watch::channel(super::Status::default());
    super::publish_monitor(&tx, 7, 0, healthy(), HealthState::Healthy);
    assert!(tx.borrow().traffic_ready());
    super::publish_monitor(&tx, 7, 0, diagnostic_dns_timeout(), HealthState::Degraded);
    assert!(!tx.borrow().traffic_ready());
    super::publish_monitor(&tx, 8, 0, diagnostic_dns_timeout(), HealthState::Healthy);
    assert!(!tx.borrow().traffic_ready());
}

#[test]
fn only_two_identical_new_network_samples_trigger_a_rebind() {
    use super::health::{path_change, PathChange::*};
    let mut pending = None;
    for (sample, expected) in [
        (Some(3), Unchanged),
        (Some(4), Pending),
        (Some(3), Unchanged),
        (Some(4), Pending),
        (None, Unchanged),
        (Some(4), Pending),
        (Some(5), Pending),
        (Some(5), Confirmed),
    ] {
        assert_eq!(path_change(&3, &mut pending, sample), expected);
    }
}
