use idrug_core::connection::*;

fn complete() -> TunEvidence {
    TunEvidence {
        core_alive: true,
        tun_process_alive: true,
        adapter_present: true,
        route_verified: true,
        dns_through_tunnel: true,
        https_bound_to_tun: true,
        udp_through_tunnel: true,
    }
}

#[test]
fn alive_process_is_not_a_verified_tunnel() {
    let mut c = Connection::default();
    let ticket = c.connect();
    assert!(c.verifying(ticket));
    assert!(!c.verified(
        ticket,
        TunEvidence {
            core_alive: true,
            tun_process_alive: true,
            ..Default::default()
        }
    ));
    assert_eq!(c.phase(), Phase::Failed);
}
#[test]
fn requires_all_tun_evidence() {
    for missing in 0..7 {
        let mut e = complete();
        match missing {
            0 => e.core_alive = false,
            1 => e.tun_process_alive = false,
            2 => e.adapter_present = false,
            3 => e.route_verified = false,
            4 => e.dns_through_tunnel = false,
            5 => e.https_bound_to_tun = false,
            _ => e.udp_through_tunnel = false,
        };
        let mut c = Connection::default();
        let t = c.connect();
        c.verifying(t);
        assert!(!c.verified(t, e));
    }
}
#[test]
fn stop_invalidates_delayed_success() {
    let mut c = Connection::default();
    let old = c.connect();
    c.verifying(old);
    let stop = c.disconnect();
    assert!(!c.verified(old, complete()));
    assert!(!c.failed(old));
    assert_eq!(c.phase(), Phase::Stopping);
    assert!(c.stopped(stop, false));
    assert_eq!(c.phase(), Phase::Idle);
}
#[test]
fn stale_stop_and_failure_cannot_damage_new_connection() {
    let mut c = Connection::default();
    let old = c.connect();
    let stop = c.disconnect();
    let new = c.connect();
    assert!(!c.stopped(stop, false));
    assert!(!c.failed(old));
    c.verifying(new);
    assert!(c.verified(new, complete()));
    assert_eq!(c.phase(), Phase::Connected);
}
#[test]
fn cannot_report_connected_before_verifying() {
    let mut c = Connection::default();
    let t = c.connect();
    assert!(!c.verified(t, complete()));
    assert_eq!(c.phase(), Phase::Preparing);
}
#[test]
fn failed_cleanup_is_never_presented_as_disconnected() {
    let mut c = Connection::default();
    c.connect();
    let stop = c.disconnect();
    assert!(!c.stopped(stop, true));
    assert_eq!(c.phase(), Phase::Failed);
}
