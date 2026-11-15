//! Runtime documents are private. Only managed loopback listeners are exposed.
use super::{ConnectionError, Result};
use idrug_core::config::{Engine, ImportedProfile};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{collections::BTreeSet, net::IpAddr};
use zeroize::Zeroizing;

pub const TUN_NAME: &str = "iDRUG Connections VPN";
pub const TUN_V4: &str = "198.18.0.1";
const MAIN: &str = "idrug-main";
const PROBE: &str = "idrug-probe";

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SplitMode {
    #[default]
    All,
    Only,
    Exclude,
}

impl std::fmt::Display for SplitMode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::All => "Все приложения",
            Self::Only => "Только выбранные",
            Self::Exclude => "Кроме выбранных",
        })
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum WebsiteMode {
    #[default]
    Global,
    Smart,
}
impl std::fmt::Display for WebsiteMode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Global => "Все сайты по правилам профиля",
            Self::Smart => "Smart: выбранные сайты через VPN",
        })
    }
}
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct SmartRules {
    #[serde(rename = "domainSuffixes")]
    pub domain_suffixes: Vec<String>,
    #[serde(rename = "domainKeywords")]
    pub domain_keywords: Vec<String>,
    #[serde(rename = "ipv4Cidrs")]
    pub ipv4_cidrs: Vec<String>,
    #[serde(rename = "ipv6Cidrs")]
    pub ipv6_cidrs: Vec<String>,
}
impl SmartRules {
    pub fn validate(&self) -> Result<()> {
        let count = self.domain_suffixes.len()
            + self.domain_keywords.len()
            + self.ipv4_cidrs.len()
            + self.ipv6_cidrs.len();
        if count > 100000
            || self
                .domain_suffixes
                .iter()
                .chain(&self.domain_keywords)
                .chain(&self.ipv4_cidrs)
                .chain(&self.ipv6_cidrs)
                .any(|v| v.is_empty() || v.len() > 253 || v.chars().any(char::is_control))
        {
            return Err(ConnectionError::Policy);
        }
        for ip in self.ipv4_cidrs.iter().chain(&self.ipv6_cidrs) {
            let Some((ip, prefix)) = ip.split_once('/') else {
                return Err(ConnectionError::Policy);
            };
            let addr = ip.parse::<IpAddr>().map_err(|_| ConnectionError::Policy)?;
            let prefix = prefix.parse::<u8>().map_err(|_| ConnectionError::Policy)?;
            if prefix > if addr.is_ipv4() { 32 } else { 128 } {
                return Err(ConnectionError::Policy);
            }
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct NetworkPolicy {
    pub ipv6: bool,
    pub allow_lan: bool,
    pub block_quic: bool,
    pub split_mode: SplitMode,
    pub apps: Vec<String>,
    pub website_mode: WebsiteMode,
    pub smart_rules: Option<SmartRules>,
}
impl Default for NetworkPolicy {
    fn default() -> Self {
        Self {
            ipv6: false,
            allow_lan: true,
            block_quic: false,
            split_mode: SplitMode::All,
            apps: vec![],
            website_mode: WebsiteMode::Global,
            smart_rules: None,
        }
    }
}
impl NetworkPolicy {
    pub fn validate(&self) -> Result<()> {
        if let Some(rules) = &self.smart_rules {
            rules.validate()?;
        }
        if self.apps.len() > 256
            || (self.split_mode == SplitMode::Only && self.apps.is_empty())
            || self.apps.iter().any(|s| {
                s.is_empty()
                    || s.len() > 260
                    || s.chars().any(char::is_control)
                    || s.contains(['/', '\\', '*', '?'])
            })
        {
            return Err(ConnectionError::Policy);
        }
        Ok(())
    }
}

#[derive(Clone)]
pub struct ProxyAuth {
    pub(crate) username: String,
    pub(crate) password: Zeroizing<String>,
}
impl ProxyAuth {
    pub fn random() -> Result<Self> {
        let mut b = [0u8; 32];
        getrandom::fill(&mut b).map_err(|_| ConnectionError::Random)?;
        let encode = |b: &[u8]| b.iter().map(|v| format!("{v:02x}")).collect::<String>();
        Ok(Self {
            username: encode(&b[..16]),
            password: Zeroizing::new(encode(&b[16..])),
        })
    }
}
impl std::fmt::Debug for ProxyAuth {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("ProxyAuth([redacted])")
    }
}

pub struct Plan {
    pub engine: Engine,
    pub(crate) core: Value,
    pub(crate) auth: ProxyAuth,
    pub proxy_port: u16,
    pub probe_port: u16,
    pub(crate) policy: NetworkPolicy,
    pub(crate) imported_direct_dns: bool,
    pub(crate) endpoints: Vec<String>,
}
impl std::fmt::Debug for Plan {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Plan")
            .field("engine", &self.engine)
            .field("document", &"[redacted]")
            .finish()
    }
}
impl Plan {
    pub fn prepare(
        profile: &ImportedProfile,
        policy: NetworkPolicy,
        proxy_port: u16,
        probe_port: u16,
    ) -> Result<Self> {
        policy.validate()?;
        if proxy_port == 0 || probe_port == 0 || proxy_port == probe_port {
            return Err(ConnectionError::Policy);
        }
        let mut policy = policy;
        if profile.summary().has_balancer
            || profile
                .backend_document()
                .pointer("/routing/rules")
                .and_then(Value::as_array)
                .is_some_and(|r| !r.is_empty())
        {
            policy.website_mode = WebsiteMode::Global;
        }
        let engine = profile.summary().engine;
        let mut core = profile.backend_document().clone();
        if let Some(resources) = profile.backend_resources() {
            expand_resources(&mut core, resources)?;
        }
        if insecure(&core) {
            return Err(ConnectionError::Policy);
        }
        if let Some(object) = core.as_object_mut() {
            object.remove("remarks");
            object.remove("name");
        }
        let auth = ProxyAuth::random()?;
        let mut endpoints = BTreeSet::new();
        let outbounds = core["outbounds"]
            .as_array()
            .ok_or(ConnectionError::Config)?;
        for o in outbounds {
            for key in ["vnext", "servers"] {
                if let Some(v) = o
                    .pointer(&format!("/settings/{key}"))
                    .and_then(Value::as_array)
                {
                    for item in v {
                        if let Some(a) = item["address"].as_str() {
                            endpoints.insert(a.to_owned());
                        }
                    }
                }
            }
            if let Some(a) = o["server"].as_str() {
                endpoints.insert(a.to_owned());
            }
        }
        // Probe routing is bound to a dedicated authenticated inbound. Ordinary
        // traffic keeps imported routing and balancing, including intentional DIRECT.
        let direct_dns = core.get("dns").is_some();
        match engine {
            Engine::Xray => {
                if core.get("reverse").is_some() || core.get("api").is_some() {
                    return Err(ConnectionError::Config);
                }
                let target = outbounds
                    .iter()
                    .find(|o| {
                        !matches!(
                            o["protocol"].as_str(),
                            Some("freedom" | "blackhole" | "dns" | "loopback")
                        )
                    })
                    .and_then(|o| o["tag"].as_str())
                    .map(str::to_owned)
                    .ok_or(ConnectionError::Config)?;
                let balancer = core
                    .pointer("/routing/balancers/0/tag")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                let old_tags = core["inbounds"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|i| i["tag"].as_str())
                    .map(str::to_owned)
                    .collect::<BTreeSet<_>>();
                core["inbounds"] = json!([
                    xray_inbound(MAIN, proxy_port, &auth),
                    xray_inbound(PROBE, probe_port, &auth)
                ]);
                core["log"] = json!({"loglevel":"warning"});
                let route = core
                    .as_object_mut()
                    .ok_or(ConnectionError::Config)?
                    .entry("routing")
                    .or_insert(json!({}));
                let rules = route
                    .as_object_mut()
                    .ok_or(ConnectionError::Config)?
                    .entry("rules")
                    .or_insert(json!([]))
                    .as_array_mut()
                    .ok_or(ConnectionError::Config)?;
                for r in rules.iter_mut() {
                    if let Some(tags) = r.get_mut("inboundTag").and_then(Value::as_array_mut) {
                        for t in tags {
                            if t.as_str().is_some_and(|t| old_tags.contains(t)) {
                                *t = json!(MAIN);
                            }
                        }
                    }
                }
                let mut probe = json!({"type":"field","inboundTag":[PROBE]});
                if let Some(b) = balancer {
                    probe["balancerTag"] = json!(b);
                } else {
                    probe["outboundTag"] = json!(target);
                }
                rules.insert(0, probe);
            }
            Engine::AmneziaWg => return Err(ConnectionError::Config),
            Engine::SingBox => {
                if core.get("endpoints").is_some() || core.get("experimental").is_some() {
                    return Err(ConnectionError::Config);
                }
                let target = core
                    .pointer("/route/final")
                    .and_then(Value::as_str)
                    .filter(|tag| {
                        outbounds.iter().any(|o| {
                            o["tag"].as_str() == Some(tag)
                                && !matches!(o["type"].as_str(), Some("direct" | "block" | "dns"))
                        })
                    })
                    .or_else(|| {
                        outbounds
                            .iter()
                            .find(|o| {
                                !matches!(o["type"].as_str(), Some("direct" | "block" | "dns"))
                            })
                            .and_then(|o| o["tag"].as_str())
                    })
                    .map(str::to_owned)
                    .ok_or(ConnectionError::Config)?;
                let old_tags = core["inbounds"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|i| i["tag"].as_str())
                    .map(str::to_owned)
                    .collect::<BTreeSet<_>>();
                core["inbounds"] = json!([
                    sing_inbound(MAIN, proxy_port, &auth),
                    sing_inbound(PROBE, probe_port, &auth)
                ]);
                core["log"] = json!({"level":"warn"});
                let route = core
                    .as_object_mut()
                    .ok_or(ConnectionError::Config)?
                    .entry("route")
                    .or_insert(json!({}));
                let rules = route
                    .as_object_mut()
                    .ok_or(ConnectionError::Config)?
                    .entry("rules")
                    .or_insert(json!([]))
                    .as_array_mut()
                    .ok_or(ConnectionError::Config)?;
                for r in rules.iter_mut() {
                    if let Some(tags) = r.get_mut("inbound").and_then(Value::as_array_mut) {
                        for t in tags {
                            if t.as_str().is_some_and(|t| old_tags.contains(t)) {
                                *t = json!(MAIN);
                            }
                        }
                    }
                }
                rules.insert(
                    0,
                    json!({"inbound":[PROBE],"action":"route","outbound":target}),
                );
            }
        }
        Ok(Self {
            engine,
            core,
            auth,
            proxy_port,
            probe_port,
            policy,
            imported_direct_dns: direct_dns,
            endpoints: endpoints.into_iter().collect(),
        })
    }
    pub fn prepare_awg(
        profile: &idrug_core::subscription::AwgProfile,
        policy: NetworkPolicy,
        port: u16,
    ) -> Result<Self> {
        policy.validate()?;
        let checked = idrug_core::subscription::parse_awg_ini(profile.backend_ini(), &profile.name)
            .map_err(|_| ConnectionError::Config)?;
        let auth = ProxyAuth::random()?;
        let core = json!({"awg":checked.backend_ini(),"port":port,"username":auth.username,"password":&*auth.password});
        Ok(Self {
            engine: Engine::AmneziaWg,
            core,
            auth,
            proxy_port: port,
            probe_port: port,
            policy,
            imported_direct_dns: false,
            endpoints: vec![checked.host],
        })
    }
    pub(crate) fn tun_spec(&self, server_ips: Vec<IpAddr>) -> TunSpec {
        TunSpec {
            port: self.proxy_port,
            probe_port: self.probe_port,
            username: self.auth.username.clone(),
            password: self.auth.password.to_string(),
            policy: self.policy.clone(),
            server_ips,
            imported_direct_dns: self.imported_direct_dns,
            core_engine: self.engine,
        }
    }
}
fn expand_resources(document: &mut Value, resources: &Value) -> Result<()> {
    fn expand(
        values: &mut Value,
        kind: &str,
        resources: &Value,
        budget: &mut usize,
        count: &mut usize,
    ) -> Result<()> {
        let Some(list) = values.as_array() else {
            return Err(ConnectionError::Config);
        };
        let prefix = if kind == "domain" {
            "geosite:"
        } else {
            "geoip:"
        };
        let mut result = vec![];
        let mut seen = BTreeSet::new();

        for value in list {
            let text = value.as_str().ok_or(ConnectionError::Config)?;
            let expanded = if let Some(code) = text.strip_prefix(prefix) {
                resources[kind][code.to_lowercase()]
                    .as_array()
                    .cloned()
                    .ok_or(ConnectionError::Config)?
            } else {
                if text.starts_with("ext:") {
                    return Err(ConnectionError::Policy);
                }
                vec![json!(text)]
            };
            for item in expanded {
                let text = item.as_str().ok_or(ConnectionError::Config)?;
                *budget = budget
                    .checked_sub(text.len())
                    .ok_or(ConnectionError::Config)?;
                *count = count.checked_sub(1).ok_or(ConnectionError::Config)?;
                if result.len() > 500000
                    || text.is_empty()
                    || text.len() > 8192
                    || text.chars().any(char::is_control)
                    || ["ext:", "geosite:", "geoip:"]
                        .iter()
                        .any(|prefix| text.starts_with(prefix))
                {
                    return Err(ConnectionError::Config);
                }
                if seen.insert(text.to_owned()) {
                    result.push(item);
                }
            }
        }
        *values = Value::Array(result);
        Ok(())
    }
    let mut budget = idrug_core::config::MAX_IMPORT_BYTES;
    let mut count = 500000;
    if let Some(rules) = document
        .pointer_mut("/routing/rules")
        .and_then(Value::as_array_mut)
    {
        for rule in rules {
            for (key, kind) in [("domain", "domain"), ("ip", "ip")] {
                if let Some(values) = rule.get_mut(key) {
                    expand(values, kind, resources, &mut budget, &mut count)?;
                }
            }
        }
    }
    if let Some(servers) = document
        .pointer_mut("/dns/servers")
        .and_then(Value::as_array_mut)
    {
        for server in servers {
            if let Some(values) = server.get_mut("domains") {
                expand(values, "domain", resources, &mut budget, &mut count)?;
            }
        }
    }
    Ok(())
}

fn insecure(v: &Value) -> bool {
    match v {
        Value::Object(o) => o.iter().any(|(k, v)| {
            ((k == "allowInsecure" || k == "insecure") && v == &Value::Bool(true)) || insecure(v)
        }),
        Value::Array(a) => a.iter().any(insecure),
        _ => false,
    }
}
fn xray_inbound(tag: &str, port: u16, auth: &ProxyAuth) -> Value {
    json!({"tag":tag,"listen":"127.0.0.1","port":port,"protocol":"socks","settings":{"auth":"password","accounts":[{"user":auth.username,"pass":&*auth.password}],"udp":true,"ip":"127.0.0.1"},"sniffing":{"enabled":true,"destOverride":["http","tls","quic"],"routeOnly":true}})
}
fn sing_inbound(tag: &str, port: u16, auth: &ProxyAuth) -> Value {
    json!({"type":"socks","tag":tag,"listen":"127.0.0.1","listen_port":port,"users":[{"username":auth.username,"password":&*auth.password}]})
}

/// The ONLY configuration accepted by the elevated TUN broker. No paths,
/// commands, arbitrary JSON, DNS endpoints or executable names from its caller.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct TunSpec {
    pub port: u16,
    pub probe_port: u16,
    pub username: String,
    pub password: String,
    pub policy: NetworkPolicy,
    pub server_ips: Vec<IpAddr>,
    pub imported_direct_dns: bool,
    pub core_engine: Engine,
}
impl TunSpec {
    pub fn document(&self) -> Result<Value> {
        self.policy.validate()?;
        if self.port == 0
            || self.probe_port == 0
            || (self.port == self.probe_port && self.core_engine != Engine::AmneziaWg)
            || self.server_ips.len() > 256
            || self.username.len() != 32
            || self.password.len() != 32
            || !self
                .username
                .bytes()
                .chain(self.password.bytes())
                .all(|b| b.is_ascii_hexdigit())
        {
            return Err(ConnectionError::Policy);
        }
        let smart = self.policy.website_mode == WebsiteMode::Smart;
        if smart && self.policy.smart_rules.is_none() {
            return Err(ConnectionError::Policy);
        }
        let split = self.policy.split_mode != SplitMode::All || smart;
        // Never silently WFP-block an imported Xray DNS resolver. This preserves
        // imported Smart policy; it is deliberately not advertised as strict DNS.
        let strict = !split && !self.imported_direct_dns;
        let mut excludes = self
            .server_ips
            .iter()
            .map(|ip| format!("{ip}/{}", if ip.is_ipv4() { 32 } else { 128 }))
            .collect::<Vec<_>>();
        if self.policy.allow_lan {
            excludes.extend(
                [
                    "10.0.0.0/8",
                    "100.64.0.0/10",
                    "127.0.0.0/8",
                    "169.254.0.0/16",
                    "172.16.0.0/12",
                    "192.168.0.0/16",
                    "::1/128",
                    "fe80::/10",
                ]
                .map(str::to_owned),
            );
        }
        let mut rules = vec![];
        // Direct-process exception is needed only for the separate Xray core.
        rules.push(json!({"process_name":[match self.core_engine{Engine::Xray=>"xray.exe",Engine::SingBox=>"sing-box.exe",Engine::AmneziaWg=>"idrug-probe.exe"}],"action":"route","outbound":"direct"}));
        // Always block/reject IPv6 to prevent leaks and enforce IPv4-only
        rules.push(json!({"ip_version":6,"action":"reject"}));
        // Only the TUN-bound ipify HTTPS request uses normal profile routing.
        // TLS sniffing supplies the domain before the generic health exception;
        // unbound desktop traffic still uses the existing direct-process rule.
        rules.push(json!({"source_ip_cidr":[format!("{TUN_V4}/32")],"network":"tcp","port":443,"action":"sniff","sniffer":["tls"],"timeout":"300ms"}));
        rules.push(json!({"source_ip_cidr":[format!("{TUN_V4}/32")],"network":"tcp","port":443,"domain":[crate::public_ip::IPIFY_HOST],"action":"route","outbound":"proxy","override_address":crate::public_ip::IPIFY_HOST}));
        // DNS/UDP and TUN health checks from the client itself use the probe
        // inbound, preventing a Smart DIRECT rule from falsely passing them.
        rules.push(json!({"source_ip_cidr":[format!("{TUN_V4}/32")],"action":"route","outbound":"health"}));
        // Direct route for desktop application (ping checks, subscriptions, UI traffic bypass TUN)
        rules.push(
            json!({"process_name":["idrug-desktop.exe"],"action":"route","outbound":"direct"}),
        );
        rules.push(json!({"domain":["idrug.pw"],"domain_suffix":[".idrug.pw"],"action":"route","outbound":"direct"}));
        rules.push(json!({"port":53,"action":"hijack-dns"}));
        rules.push(json!({"network":"udp","ip_cidr":["198.18.0.2/32"],"port":[1900,5351],"action":"reject","method":"drop"}));
        if self.policy.allow_lan {
            rules.push(json!({"ip_is_private":true,"action":"route","outbound":"direct"}));
        }
        if self.policy.block_quic {
            rules.push(json!({"network":"udp","port":443,"action":"reject"}));
        }
        if self.policy.split_mode == SplitMode::Exclude {
            rules.push(
                json!({"process_name":self.policy.apps,"action":"route","outbound":"direct"}),
            );
        }
        if smart {
            let values = self
                .policy
                .smart_rules
                .as_ref()
                .ok_or(ConnectionError::Policy)?;
            let mut sniff =
                json!({"action":"sniff","sniffer":["http","tls","quic"],"timeout":"300ms"});
            if self.policy.split_mode == SplitMode::Only {
                sniff["process_name"] = json!(self.policy.apps);
            }
            rules.push(sniff);
            for (key, values) in [
                ("domain_suffix", &values.domain_suffixes),
                ("domain_keyword", &values.domain_keywords),
                ("ip_cidr", &values.ipv4_cidrs),
                ("ip_cidr", &values.ipv6_cidrs),
            ] {
                if values.is_empty() {
                    continue;
                }
                let mut r = json!({"action":"route","outbound":"proxy"});
                r[key] = json!(values);
                if self.policy.split_mode == SplitMode::Only {
                    r["process_name"] = json!(self.policy.apps);
                }
                rules.push(r);
            }
        }
        match self.policy.split_mode {
            SplitMode::Only => rules
                .push(json!({"process_name":self.policy.apps,"action":"route","outbound":"proxy"})),
            SplitMode::Exclude => {}
            SplitMode::All => {}
        }
        // Capture IPv6 even in IPv4-only mode; the reject rule must see it.
        // Otherwise the physical IPv6 default route would bypass this TUN.
        // Use the built-in gvisor userspace TCP/UDP stack so Windows Defender
        // Firewall on "Unidentified network" (Public) Wintun adapters never
        // drops inbound NAT TCP SYN packets to sing-box's local listener.
        let addresses = vec!["198.18.0.1/30", "fdfe:dcba:9876::1/126"];
        let mut document = json!({"log":{"level":"warn"},"certificate":{"store":"mozilla"},"dns":{"reverse_mapping":smart,"servers":[{"type":"https","tag":"secure","server":"1.1.1.1","path":"/dns-query","tls":{"enabled":true,"server_name":"cloudflare-dns.com"},"detour":"health"}],"final":"secure","strategy":"ipv4_only"},"inbounds":[{"type":"tun","tag":"tun-in","interface_name":TUN_NAME,"address":addresses,"mtu":1400,"auto_route":true,"strict_route":strict,"route_exclude_address":excludes,"stack":"gvisor"}],"outbounds":[{"type":"socks","tag":"proxy","server":"127.0.0.1","server_port":self.port,"version":"5","username":self.username,"password":self.password},{"type":"socks","tag":"health","server":"127.0.0.1","server_port":self.probe_port,"version":"5","username":self.username,"password":self.password},{"type":"direct","tag":"direct"}],"route":{"auto_detect_interface":true,"default_domain_resolver":"secure","rules":rules,"final":if self.policy.split_mode==SplitMode::Only||smart{"direct"}else{"proxy"}}});
        if split {
            let servers = document["dns"]["servers"]
                .as_array_mut()
                .ok_or(ConnectionError::Config)?;
            servers.push(json!({"type":"https","tag":"direct-dns","server":"1.1.1.1","path":"/dns-query","tls":{"enabled":true,"server_name":"cloudflare-dns.com"}}));
            document["dns"]["final"] = json!("direct-dns");
            document["route"]["default_domain_resolver"] = json!("direct-dns");
            if let Some(rules) = &self.policy.smart_rules {
                let mut dns_rules = vec![];
                if !rules.domain_suffixes.is_empty() {
                    dns_rules.push(json!({"domain_suffix":rules.domain_suffixes,"action":"route","server":"secure"}));
                }
                if !rules.domain_keywords.is_empty() {
                    dns_rules.push(json!({"domain_keyword":rules.domain_keywords,"action":"route","server":"secure"}));
                }
                document["dns"]["rules"] = json!(dns_rules);
            }
        }
        Ok(document)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn imported(value: Value) -> ImportedProfile {
        idrug_core::config::import_json(&serde_json::to_vec(&value).unwrap())
            .unwrap()
            .profiles
            .remove(0)
    }
    #[test]
    fn automatic_document_keeps_all_exits_balancer_dns_and_rules() {
        let outbounds=(0..6).map(|i|json!({"tag":format!("p{i}"),"protocol":"socks","settings":{"servers":[{"address":"example.com","port":443}]}})).collect::<Vec<_>>();
        let doc = json!({"outbounds":outbounds,"dns":{"servers":["1.1.1.1"]},"routing":{"balancers":[{"tag":"automatic","selector":["p"],"strategy":{"type":"random"}}],"rules":[{"type":"field","domain":["domain:example.org"],"outboundTag":"p3"}]},"policy":{"levels":{"0":{"connIdle":300}}}});
        let p = Plan::prepare(
            &imported(doc.clone()),
            NetworkPolicy::default(),
            25001,
            25002,
        )
        .unwrap();
        assert_eq!(p.core["outbounds"], doc["outbounds"]);
        assert_eq!(p.core["dns"], doc["dns"]);
        assert_eq!(p.core["policy"], doc["policy"]);
        assert_eq!(p.core["routing"]["balancers"], doc["routing"]["balancers"]);
        assert_eq!(p.core["routing"]["rules"][1], doc["routing"]["rules"][0]);
        assert_eq!(p.core["routing"]["rules"][0]["balancerTag"], "automatic");
        assert!(p.core["inbounds"]
            .as_array()
            .unwrap()
            .iter()
            .all(|i| i["listen"] == "127.0.0.1" && i["settings"]["auth"] == "password"));
        assert!(!format!("{p:?}").contains(&p.auth.password.to_string()));
    }
    #[test]
    fn tun_policy_has_separate_health_route_and_preserves_dns_policy() {
        let p=Plan::prepare(&imported(json!({"dns":{"servers":["localhost"]},"outbounds":[{"protocol":"socks","tag":"p","settings":{"servers":[{"address":"example.com","port":443}]}}]})),NetworkPolicy::default(),25001,25002).unwrap();
        let spec = p.tun_spec(vec![]);
        let doc = spec.document().unwrap();
        assert_eq!(doc["inbounds"][0]["strict_route"], false);
        assert_eq!(doc["inbounds"][0]["stack"], "gvisor");
        assert_eq!(doc["outbounds"][1]["server_port"], 25002);
        let health = doc["route"]["rules"]
            .as_array()
            .unwrap()
            .iter()
            .find(|rule| rule["outbound"] == "health")
            .unwrap();
        assert_eq!(health["source_ip_cidr"], json!([format!("{TUN_V4}/32")]));
        let mut invalid = serde_json::to_value(&spec).unwrap();
        invalid["executable"] = json!("cmd.exe");
        assert!(serde_json::from_value::<TunSpec>(invalid).is_err());
    }
    #[test]
    fn ipify_uses_main_profile_route_before_health_without_a_direct_bypass() {
        let profile =
            idrug_core::subscription::parse_proxy_uri("socks5://example.com:1080").unwrap();
        let plan = Plan::prepare(&profile, NetworkPolicy::default(), 25001, 25002).unwrap();
        let doc = plan.tun_spec(vec![]).document().unwrap();
        let rules = doc["route"]["rules"].as_array().unwrap();
        let health = rules
            .iter()
            .position(|r| r["outbound"] == "health")
            .unwrap();
        let ipify = rules
            .iter()
            .position(|r| r["domain"] == json!([crate::public_ip::IPIFY_HOST]))
            .unwrap();
        let rule = &rules[ipify];
        assert!(ipify < health);
        assert_eq!(rule["source_ip_cidr"], json!([format!("{TUN_V4}/32")]));
        assert_eq!(rule["outbound"], "proxy");
        assert_eq!(rule["network"], "tcp");
        assert_eq!(rule["port"], 443);
        // Domain forwarded to the main SOCKS inbound so both Xray and sing-box
        // imports can apply their domain-based rules, not only an IP fallback.
        assert_eq!(rule["override_address"], crate::public_ip::IPIFY_HOST);
        assert_eq!(rules[ipify - 1]["action"], "sniff");
        assert_eq!(rules[ipify - 1]["sniffer"], json!(["tls"]));
        assert_eq!(rules[1]["ip_version"], 6);
        assert_eq!(rules[1]["action"], "reject");
    }

    #[test]
    fn rejects_empty_only_list_and_invalid_ports() {
        assert!(NetworkPolicy {
            split_mode: SplitMode::Only,
            ..NetworkPolicy::default()
        }
        .validate()
        .is_err());
        assert!(NetworkPolicy {
            apps: vec!["bad.exe\ncmd".into()],
            ..NetworkPolicy::default()
        }
        .validate()
        .is_err());
    }
}

#[cfg(test)]
mod resource_tests {
    use super::*;
    #[test]
    fn expands_geo_in_runtime_only_and_rejects_unknown_categories() {
        let mut doc = json!({"routing":{"rules":[{"domain":["geosite:ru"],"ip":["geoip:ru"]}]},"dns":{"servers":[{"domains":["geosite:ru"]}]}});
        let resources =
            json!({"domain":{"ru":["domain:example.ru"]},"ip":{"ru":["203.0.113.0/24"]}});
        expand_resources(&mut doc, &resources).unwrap();
        assert_eq!(doc["routing"]["rules"][0]["domain"][0], "domain:example.ru");
        assert_eq!(doc["dns"]["servers"][0]["domains"][0], "domain:example.ru");
        let mut bad = json!({"routing":{"rules":[{"domain":["geosite:missing"]}]}});
        assert!(expand_resources(&mut bad, &resources).is_err());
    }
    #[test]
    fn ipv4_only_mode_captures_and_rejects_ipv6() {
        let p = idrug_core::subscription::parse_proxy_uri("socks5://example.com:1080").unwrap();
        let plan = Plan::prepare(
            &p,
            NetworkPolicy {
                ipv6: false,
                ..NetworkPolicy::default()
            },
            25001,
            25002,
        )
        .unwrap();
        let doc = plan.tun_spec(vec![]).document().unwrap();
        assert_eq!(doc["inbounds"][0]["address"][1], "fdfe:dcba:9876::1/126");
        let rules = doc["route"]["rules"].as_array().unwrap();
        let reject = rules
            .iter()
            .position(|r| r["ip_version"] == 6 && r["action"] == "reject")
            .unwrap();
        let health = rules
            .iter()
            .position(|r| r["outbound"] == "health")
            .unwrap();
        assert!(
            reject < health,
            "IPv6 must be blocked before generic health and routing exceptions"
        );
    }
}
