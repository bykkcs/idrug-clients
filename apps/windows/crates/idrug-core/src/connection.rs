//! Intent ownership independent of UI. Stale probes can never reconnect after Stop.
use serde::Serialize;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Ticket(u64);

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Idle,
    Preparing,
    Verifying,
    Connected,
    Stopping,
    Failed,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct TunEvidence {
    pub core_alive: bool,
    pub tun_process_alive: bool,
    pub adapter_present: bool,
    pub route_verified: bool,
    pub dns_through_tunnel: bool,
    pub https_bound_to_tun: bool,
    pub udp_through_tunnel: bool,
}

impl TunEvidence {
    pub fn complete(self) -> bool {
        self.core_alive
            && self.tun_process_alive
            && self.adapter_present
            && self.route_verified
            && self.dns_through_tunnel
            && self.https_bound_to_tun
            && self.udp_through_tunnel
    }
}

#[derive(Debug)]
pub struct Connection {
    generation: u64,
    phase: Phase,
    desired: bool,
}

impl Default for Connection {
    fn default() -> Self {
        Self {
            generation: 0,
            phase: Phase::Idle,
            desired: false,
        }
    }
}

impl Connection {
    pub fn phase(&self) -> Phase {
        self.phase
    }
    pub fn connect(&mut self) -> Ticket {
        self.generation = self
            .generation
            .checked_add(1)
            .expect("intent generation exhausted");
        self.desired = true;
        self.phase = Phase::Preparing;
        Ticket(self.generation)
    }
    pub fn verifying(&mut self, ticket: Ticket) -> bool {
        if !self.current(ticket) || self.phase != Phase::Preparing {
            return false;
        }
        self.phase = Phase::Verifying;
        true
    }
    pub fn verified(&mut self, ticket: Ticket, evidence: TunEvidence) -> bool {
        if !self.current(ticket) || self.phase != Phase::Verifying {
            return false;
        }
        self.phase = if evidence.complete() {
            Phase::Connected
        } else {
            Phase::Failed
        };
        evidence.complete()
    }
    pub fn failed(&mut self, ticket: Ticket) -> bool {
        if !self.current(ticket) {
            return false;
        }
        self.phase = Phase::Failed;
        true
    }
    pub fn disconnect(&mut self) -> Ticket {
        self.generation = self
            .generation
            .checked_add(1)
            .expect("intent generation exhausted");
        self.desired = false;
        self.phase = Phase::Stopping;
        Ticket(self.generation)
    }
    pub fn stopped(&mut self, ticket: Ticket, owned_processes_remain: bool) -> bool {
        if ticket.0 != self.generation || self.desired || self.phase != Phase::Stopping {
            return false;
        }
        self.phase = if owned_processes_remain {
            Phase::Failed
        } else {
            Phase::Idle
        };
        !owned_processes_remain
    }
    fn current(&self, ticket: Ticket) -> bool {
        self.desired && ticket.0 == self.generation
    }
}
