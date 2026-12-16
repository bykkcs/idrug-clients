use super::adapter::*;

#[test]
fn test_detect_physical_adapter() {
    let phy = detect_physical_adapter();
    if phy.if_index == 0 {
        assert!(phy.gateway.is_empty() && phy.adapter_name.is_empty());
        assert_eq!(phy.lan_ip, [0; 4]);
        return;
    }
    assert!(!is_virtual_adapter(phy.if_index));
    assert!(phy.lan_ip != [0, 0, 0, 0]);
    assert!(phy.gateway.parse::<std::net::Ipv4Addr>().is_ok());
    assert_ne!(phy.gateway, "On-link");
}
