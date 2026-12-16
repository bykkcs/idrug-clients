//! Active-store IP Helper routes. Keep a receipt for each successful create.
//! Never delete by gateway, adapter alias or a recycled interface index.
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use windows_sys::Win32::{
    Foundation::{ERROR_INVALID_DATA, ERROR_NOT_FOUND, ERROR_OBJECT_ALREADY_EXISTS},
    NetworkManagement::{IpHelper::*, Ndis::NET_LUID_LH},
    Networking::WinSock::{AF_INET, AF_INET6, MIB_IPPROTO_NETMGMT, SOCKADDR_INET},
};

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub(super) struct Route {
    luid: u64,
    prefix: IpAddr,
    len: u8,
    next: IpAddr,
    metric: u32,
}

pub(super) fn interface_luid(index: u32) -> Result<u64, u32> {
    let mut luid = NET_LUID_LH { Value: 0 };
    let code = unsafe { ConvertInterfaceIndexToLuid(index, &mut luid) };
    let value = unsafe { luid.Value };
    if code != 0 {
        Err(code)
    } else if value == 0 {
        Err(ERROR_NOT_FOUND)
    } else {
        Ok(value)
    }
}

fn socket(ip: IpAddr) -> SOCKADDR_INET {
    let mut addr: SOCKADDR_INET = unsafe { std::mem::zeroed() };
    match ip {
        IpAddr::V4(ip) => {
            addr.Ipv4.sin_family = AF_INET;
            addr.Ipv4.sin_addr.S_un.S_addr = u32::from_ne_bytes(ip.octets());
        }
        IpAddr::V6(ip) => {
            addr.Ipv6.sin6_family = AF_INET6;
            addr.Ipv6.sin6_addr.u.Byte = ip.octets();
        }
    }
    addr
}

impl Route {
    pub(super) fn bypass(luid: u64, ip: [u8; 4], gateway: Ipv4Addr) -> Self {
        Self {
            luid,
            prefix: ip.into(),
            len: 32,
            next: gateway.into(),
            metric: 1,
        }
    }

    fn row(self) -> MIB_IPFORWARD_ROW2 {
        let mut row: MIB_IPFORWARD_ROW2 = unsafe { std::mem::zeroed() };
        unsafe { InitializeIpForwardEntry(&mut row) };
        row.InterfaceLuid.Value = self.luid;
        row.DestinationPrefix.Prefix = socket(self.prefix);
        row.DestinationPrefix.PrefixLength = self.len;
        row.NextHop = socket(self.next);
        row.SitePrefixLength = 0;
        row.Metric = self.metric;
        row.Protocol = MIB_IPPROTO_NETMGMT;
        row.Loopback = 0;
        row.AutoconfigureAddress = 0;
        row.Publish = 0;
        row.Immortal = 0;
        row
    }
}

pub(super) fn captures(luid: u64, gateway: [u8; 4], scoped: bool, v6: bool) -> Vec<Route> {
    let default = Route {
        luid,
        prefix: Ipv4Addr::UNSPECIFIED.into(),
        len: 0,
        next: gateway.into(),
        metric: 60_000,
    };
    if scoped {
        return vec![default];
    }
    let lower = Route {
        len: 1,
        metric: 1,
        ..default
    };
    let mut routes = vec![
        lower,
        Route {
            prefix: [128, 0, 0, 0].into(),
            ..lower
        },
    ];
    if v6 {
        for value in [0u128, 1 << 127] {
            routes.push(Route {
                prefix: Ipv6Addr::from(value).into(),
                next: Ipv6Addr::UNSPECIFIED.into(),
                ..lower
            });
        }
    }
    routes
}

trait Table {
    fn create(&mut self, route: Route) -> u32;
    fn verify(&mut self, route: Route) -> u32;
    fn delete(&mut self, route: Route) -> u32;
}
struct Windows;

impl Table for Windows {
    fn create(&mut self, route: Route) -> u32 {
        unsafe { CreateIpForwardEntry2(&route.row()) }
    }
    fn verify(&mut self, route: Route) -> u32 {
        // GetIpForwardEntry2 looks up LUID + destination prefix + next hop.
        let mut row = route.row();
        let err = unsafe { GetIpForwardEntry2(&mut row) };
        if err != 0 {
            return err;
        }
        if unsafe { row.InterfaceLuid.Value } != route.luid
            || row.Metric != route.metric
            || row.Protocol != MIB_IPPROTO_NETMGMT
            || row.Loopback != 0
            || row.Publish != 0
        {
            return ERROR_INVALID_DATA;
        }
        0
    }
    fn delete(&mut self, route: Route) -> u32 {
        unsafe { DeleteIpForwardEntry2(&route.row()) }
    }
}

#[derive(Default)]
pub(super) struct OwnedRoutes(Vec<Route>);

impl OwnedRoutes {
    pub fn install(&mut self, routes: &[Route]) -> Result<(), u32> {
        self.apply(&mut Windows, routes)
    }
    pub fn clear(&mut self) -> bool {
        self.remove_from(&mut Windows, 0)
    }
    fn apply(&mut self, table: &mut impl Table, routes: &[Route]) -> Result<(), u32> {
        let start = self.0.len();
        for &route in routes {
            let code = match table.create(route) {
                0 => {
                    self.0.push(route);
                    table.verify(route)
                }
                ERROR_OBJECT_ALREADY_EXISTS => table.verify(route),
                other => other,
            };
            if code != 0 {
                self.remove_from(table, start);
                return Err(code);
            }
        }
        Ok(())
    }

    fn remove_from(&mut self, table: &mut impl Table, start: usize) -> bool {
        for i in (start..self.0.len()).rev() {
            let route = self.0[i];
            let gone = match table.verify(route) {
                ERROR_NOT_FOUND => true,
                0 => {
                    matches!(table.delete(route), 0 | ERROR_NOT_FOUND)
                        && table.verify(route) == ERROR_NOT_FOUND
                }
                _ => false,
            };
            if gone {
                self.0.remove(i);
            }
        }
        self.0.len() == start
    }
}

impl Drop for OwnedRoutes {
    fn drop(&mut self) {
        if !self.0.is_empty() && !self.clear() {
            crate::config::push_log(
                crate::config::LOG_WARN,
                "Could not confirm removal of owned routes",
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[derive(Default)]
    struct Fake {
        rows: Vec<Route>,
        deleted: Vec<Route>,
        fail: Option<Route>,
        changed: Option<Route>,
    }
    impl Table for Fake {
        fn create(&mut self, row: Route) -> u32 {
            if self.fail == Some(row) {
                return 5;
            }
            if self.rows.contains(&row) {
                return ERROR_OBJECT_ALREADY_EXISTS;
            }
            self.rows.push(row);
            0
        }
        fn verify(&mut self, row: Route) -> u32 {
            if self.changed == Some(row) {
                ERROR_INVALID_DATA
            } else if self.rows.contains(&row) {
                0
            } else {
                ERROR_NOT_FOUND
            }
        }
        fn delete(&mut self, row: Route) -> u32 {
            self.deleted.push(row);
            self.rows.retain(|&r| r != row);
            0
        }
    }
    #[test]
    fn windows_row_has_scoped_metric_and_explicit_prefixes() {
        let scoped = captures(75, [198, 18, 0, 2], true, false);
        assert_eq!(scoped.len(), 1);
        let row = scoped[0].row();
        assert_eq!(
            (
                row.Metric,
                row.DestinationPrefix.PrefixLength,
                row.SitePrefixLength
            ),
            (60_000, 0, 0)
        );
        assert_eq!(unsafe { row.InterfaceLuid.Value }, 75);
        let rows = captures(75, [198, 18, 0, 2], false, false);
        assert_eq!(rows.len(), 2);
        for (r, high) in rows.iter().zip([0, 128]) {
            let row = r.row();
            assert_eq!(row.Metric, 1);
            assert_eq!(row.DestinationPrefix.PrefixLength, 1);
            assert_eq!(
                unsafe {
                    row.DestinationPrefix
                        .Prefix
                        .Ipv4
                        .sin_addr
                        .S_un
                        .S_addr
                        .to_ne_bytes()
                },
                [high, 0, 0, 0]
            );
            assert_eq!(
                unsafe { row.NextHop.Ipv4.sin_addr.S_un.S_addr.to_ne_bytes() },
                [198, 18, 0, 2]
            );
        }
    }

    #[test]
    fn partial_add_rolls_back_only_owned_rows_in_reverse_order() {
        let rows = captures(75, [198, 18, 0, 2], false, true);
        let mut table = Fake {
            rows: vec![rows[1]],
            fail: Some(rows[3]),
            ..Fake::default()
        };
        let mut owned = std::mem::ManuallyDrop::new(OwnedRoutes::default());
        assert_eq!(owned.apply(&mut table, &rows), Err(5));
        assert_eq!(table.deleted, [rows[2], rows[0]]);
        assert_eq!(table.rows, [rows[1]]);
        assert!(owned.0.is_empty());
    }
    #[test]
    fn changed_and_preexisting_routes_are_not_owned() {
        let rows = captures(75, [198, 18, 0, 2], false, false);
        let mut table = Fake {
            rows: vec![rows[1]],
            changed: Some(rows[1]),
            ..Fake::default()
        };
        let mut owned = std::mem::ManuallyDrop::new(OwnedRoutes::default());
        assert_eq!(owned.apply(&mut table, &rows), Err(ERROR_INVALID_DATA));
        assert_eq!(table.deleted, [rows[0]]);
        table.changed = None;
        owned.apply(&mut table, &rows).unwrap();
        owned.apply(&mut table, &rows).unwrap();
        table.changed = Some(rows[0]);
        assert!(!owned.remove_from(&mut table, 0));
        assert_eq!(table.deleted, [rows[0]]);
        table.changed = None;
        assert!(owned.remove_from(&mut table, 0));
        assert_eq!(table.rows, [rows[1]]);
    }
}
