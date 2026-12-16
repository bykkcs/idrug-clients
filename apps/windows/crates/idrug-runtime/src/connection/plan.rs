//! Runtime documents are private. Only managed loopback listeners are exposed.
use super::{ConnectionError, Result};
use idrug_core::config::{Engine, ImportedProfile};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{BTreeSet, HashSet},
    net::IpAddr,
};
use zeroize::Zeroizing;

pub const TUN_NAME: &str = "iDRUG VPN";
pub const TUN_V4: &str = "198.18.0.1";
pub(super) const TUN_DNS_PRIMARY: std::net::Ipv4Addr = std::net::Ipv4Addr::new(1, 1, 1, 1);
pub(super) const TUN_DNS_SECONDARY: std::net::Ipv4Addr = std::net::Ipv4Addr::new(1, 0, 0, 1);
const MAIN: &str = "idrug-main";
const PROBE: &str = "idrug-probe";

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum SplitMode {
    #[default]
    All,
    #[serde(alias = "proxifier")]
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
#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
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
        if count == 0
            || count > 250_000
            || self
                .domain_suffixes
                .iter()
                .chain(&self.domain_keywords)
                .chain(&self.ipv4_cidrs)
                .chain(&self.ipv6_cidrs)
                .any(|v| {
                    v.is_empty()
                        || v.trim() != v
                        || v.len() > 253
                        || v.chars().any(char::is_control)
                })
        {
            return Err(ConnectionError::Policy);
        }
        for (ip, v4) in self
            .ipv4_cidrs
            .iter()
            .map(|ip| (ip, true))
            .chain(self.ipv6_cidrs.iter().map(|ip| (ip, false)))
        {
            let Some((ip, prefix)) = ip.split_once('/') else {
                return Err(ConnectionError::Policy);
            };
            let addr = ip.parse::<IpAddr>().map_err(|_| ConnectionError::Policy)?;
            let prefix = prefix.parse::<u8>().map_err(|_| ConnectionError::Policy)?;
            if addr.is_ipv4() != v4 || prefix > if v4 { 32 } else { 128 } {
                return Err(ConnectionError::Policy);
            }
        }
        Ok(())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(default, deny_unknown_fields)]
pub struct NetworkPolicy {
    pub ipv6: bool,
    pub allow_lan: bool,
    pub block_quic: bool,
    // Accept preferences saved by 0.1.10 without restoring its bridge.
    #[serde(default, rename = "wsl_http_port", skip_serializing)]
    pub legacy_wsl_http_port: Option<u16>,
    pub split_mode: SplitMode,
    pub apps: Vec<String>,
    pub website_mode: WebsiteMode,
    pub smart_rules: Option<std::sync::Arc<SmartRules>>,
}
impl Default for NetworkPolicy {
    fn default() -> Self {
        Self {
            ipv6: false,
            allow_lan: true,
            block_quic: false,
            legacy_wsl_http_port: None,
            split_mode: SplitMode::All,
            apps: vec![],
            website_mode: WebsiteMode::Global,
            smart_rules: None,
        }
    }
}
impl NetworkPolicy {
    /// Gaming captures all apps over IPv4 while preserving the regular VPN selection.
    pub fn gaming_full_tunnel(&self) -> Self {
        Self {
            ipv6: false,
            allow_lan: false,
            ..Self::default()
        }
    }

    pub fn application_name(selection: &str) -> &str {
        selection.rsplit(['\\', '/']).next().unwrap_or(selection)
    }

    /// The broker accepts plain executable names for existing preferences and
    /// absolute DOS drive paths for new selections. Never user-supplied device
    /// paths, UNC names, ADS, environment expansion, or relative components.
    pub fn valid_application(selection: &str) -> bool {
        if selection.is_empty()
            || selection.trim() != selection
            || selection.len() > 4096
            || selection.chars().any(char::is_control)
            || selection.contains(['/', '*', '?', '"', '|', '<', '>'])
            || Self::is_wsl_app(selection)
        {
            return false;
        }
        let name = Self::application_name(selection);
        if name.len() <= 4
            || !name
                .get(name.len() - 4..)
                .is_some_and(|ext| ext.eq_ignore_ascii_case(".exe"))
        {
            return false;
        }
        let components = if selection.contains('\\') {
            let b = selection.as_bytes();
            if b.len() < 4 || !b[0].is_ascii_alphabetic() || &b[1..3] != b":\\" {
                return false;
            }
            &selection[3..]
        } else {
            if selection.contains([',', ';']) {
                return false;
            }
            selection
        };
        components.split('\\').all(|c| {
            !c.is_empty()
                && c.encode_utf16().count() <= 255
                && !c.contains(':')
                && !c.ends_with([' ', '.'])
                && !matches!(
                    c.split('.')
                        .next()
                        .unwrap_or_default()
                        .trim_end()
                        .to_ascii_uppercase()
                        .as_str(),
                    "CON"
                        | "NUL"
                        | "PRN"
                        | "AUX"
                        | "CONIN$"
                        | "CONOUT$"
                        | "COM1"
                        | "COM2"
                        | "COM3"
                        | "COM4"
                        | "COM5"
                        | "COM6"
                        | "COM7"
                        | "COM8"
                        | "COM9"
                        | "LPT1"
                        | "LPT2"
                        | "LPT3"
                        | "LPT4"
                        | "LPT5"
                        | "LPT6"
                        | "LPT7"
                        | "LPT8"
                        | "LPT9"
                )
        })
    }

    pub fn is_wsl_app(name: &str) -> bool {
        let name = Self::application_name(name);
        [
            "wsl",
            "wsl.exe",
            "wslhost.exe",
            "wslservice.exe",
            "vmmemWSL",
        ]
        .iter()
        .any(|entry| name.trim().eq_ignore_ascii_case(entry))
    }

    pub fn remove_legacy_wsl(&mut self) {
        let before = self.apps.len();
        self.apps.retain(|name| !Self::is_wsl_app(name));
        if self.apps.is_empty() && before != 0 {
            self.split_mode = SplitMode::All;
        }
    }

    pub fn validate(&self) -> Result<()> {
        if let Some(rules) = &self.smart_rules {
            rules.validate()?;
        }
        if self.apps.len() > 256
            || (self.split_mode == SplitMode::Only && self.apps.is_empty())
            || self.apps.iter().any(|s| !Self::valid_application(s))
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
/// Profiles with a provider routing table keep that table. The GUI, cache
/// loader, and final runtime all use this predicate.
pub fn profile_routes_websites(document: &Value) -> bool {
    ["/routing/rules", "/routing/balancers"]
        .into_iter()
        .any(|key| {
            document
                .pointer(key)
                .and_then(Value::as_array)
                .is_some_and(|items| !items.is_empty())
        })
}

impl NetworkPolicy {
    pub fn for_profile(mut self, profile: &ImportedProfile) -> Self {
        if profile.summary().has_balancer || profile_routes_websites(profile.backend_document()) {
            self.website_mode = WebsiteMode::Global;
        }
        if self.website_mode == WebsiteMode::Global {
            self.smart_rules = None;
        }
        self
    }
}

impl Plan {
    pub fn prepare(
        profile: &ImportedProfile,
        policy: NetworkPolicy,
        proxy_port: u16,
        probe_port: u16,
    ) -> Result<Self> {
        let mut policy = policy.for_profile(profile);
        policy.ipv6 = false;
        policy.validate()?;
        if proxy_port == 0 || probe_port == 0 || proxy_port == probe_port {
            return Err(ConnectionError::Policy);
        }
        let engine = profile.summary().engine;
        let mut core = profile.backend_document().clone();
        if let Some(resources) = profile.backend_resources() {
            expand_resources(&mut core, resources)?;
        }
        if core
            .get("dns")
            .is_some_and(|v| !v.is_object() && !v.is_null())
            || core["outbounds"].as_array().is_none_or(|outs| {
                outs.iter().any(|out| {
                    !out.is_object()
                        || [
                            out.get("streamSettings"),
                            out.pointer("/streamSettings/sockopt"),
                        ]
                        .into_iter()
                        .flatten()
                        .any(|v| !v.is_object() && !v.is_null())
                })
            })
        {
            return Err(ConnectionError::Config);
        }
        validate_execution_fields(engine, &core)?;
        if let Some(object) = core.as_object_mut() {
            if engine == Engine::Xray {
                // Metadata stays in the library. Only runtime-owned sections
                // and supported client configuration may reach Xray.
                object.retain(|name, _| XRAY_SECTIONS.contains(&name.as_str()));
            } else {
                object.remove("remarks");
                object.remove("name");
            }
        }
        let auth = ProxyAuth::random()?;
        // A valid standalone Xray outbound may have no tag. Give such
        // outbounds local, non-colliding names for the authenticated inbounds.
        if engine == Engine::Xray {
            let outputs = core["outbounds"]
                .as_array_mut()
                .ok_or(ConnectionError::Config)?;
            let mut used: BTreeSet<_> = outputs
                .iter()
                .filter_map(|out| out["tag"].as_str().map(str::to_owned))
                .collect();
            let mut next = 0usize;
            for out in outputs {
                if out
                    .get("tag")
                    .is_none_or(|tag| tag.is_null() || tag.as_str() == Some(""))
                {
                    loop {
                        next += 1;
                        let tag = format!("idrug-out-{next}");
                        if used.insert(tag.clone()) {
                            out["tag"] = json!(tag);
                            break;
                        }
                    }
                }
            }
        }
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
            if let Some(address) = o.pointer("/settings/address").and_then(Value::as_str) {
                if o.pointer("/settings/port")
                    .and_then(Value::as_u64)
                    .is_some()
                {
                    endpoints.insert(address.to_owned());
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
                let proxy_tags: Vec<String> = outbounds
                    .iter()
                    .filter(|outbound| {
                        !matches!(
                            outbound["protocol"].as_str(),
                            Some("freedom" | "blackhole" | "dns" | "loopback")
                        )
                    })
                    .filter_map(|outbound| outbound["tag"].as_str().map(str::to_owned))
                    .collect();
                let target = proxy_tags.first().ok_or(ConnectionError::Config)?;
                let balancers: Vec<String> = core
                    .pointer("/routing/balancers")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(|balancer| balancer["tag"].as_str().map(str::to_owned))
                    .collect();
                let implicit_proxy = balancers.is_empty()
                    && outbounds.first().and_then(|o| o["tag"].as_str()) == Some(target.as_str());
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
                // Probe traffic should exercise the provider's matching proxy
                // rules before using a fallback. It must not use a DIRECT rule.
                let (target_key, fallback_tag) = balancers
                    .first()
                    .map_or(("outboundTag", target), |tag| ("balancerTag", tag));
                let mut fallback = json!({"type":"field","inboundTag":[PROBE]});
                fallback[target_key] = json!(fallback_tag);
                let candidates: Vec<_> =
                    rules
                        .iter()
                        .filter(|rule| {
                            let matches_main =
                                rule.get("inboundTag").and_then(Value::as_array).is_none_or(
                                    |tags| tags.is_empty() || tags.iter().any(|tag| tag == MAIN),
                                );
                            let proxy_route = rule["outboundTag"]
                                .as_str()
                                .is_some_and(|tag| proxy_tags.iter().any(|item| item == tag))
                                || rule["balancerTag"]
                                    .as_str()
                                    .is_some_and(|tag| balancers.iter().any(|item| item == tag));
                            matches_main && proxy_route
                        })
                        .collect();
                // In a first-match table only the tail can be folded into the
                // fallback. An earlier fallback-target rule may shadow a service
                // exception. Preserve unknown fields that may have side effects.
                let keep = candidates
                    .iter()
                    .rposition(|r| {
                        let pure_fallback = r[target_key].as_str() == Some(fallback_tag.as_str())
                            && r["type"].as_str() == Some("field")
                            && r.as_object().is_some_and(|fields| {
                                fields.keys().all(|k| {
                                    k == target_key
                                        || matches!(
                                            k.as_str(),
                                            "type"
                                                | "inboundTag"
                                                | "ruleTag"
                                                | "domain"
                                                | "ip"
                                                | "port"
                                                | "network"
                                        )
                                })
                            });
                        !pure_fallback
                    })
                    .map_or(0, |index| index + 1);
                let has_provider_rules = !rules.is_empty();
                let mut probe_rules = Vec::with_capacity(keep + 1);
                for rule in candidates.into_iter().take(keep) {
                    let mut copy = rule.clone();
                    if let Some(fields) = copy.as_object_mut() {
                        fields.remove("ruleTag");
                        fields.insert("inboundTag".into(), json!([PROBE]));
                    }
                    probe_rules.push(copy);
                }
                probe_rules.push(fallback);
                rules.splice(0..0, probe_rules);
                let smart_split = policy.split_mode != SplitMode::All
                    && policy.website_mode == WebsiteMode::Smart;
                if !(has_provider_rules || implicit_proxy || smart_split) {
                    // Without routing rules Xray would otherwise send unmatched
                    // traffic to the first outbound, which can be a DIRECT helper.
                    let mut main = json!({"type":"field","inboundTag":[MAIN]});
                    main[target_key] = json!(fallback_tag);
                    rules.push(main);
                }
                // Profiles with their own routing already forced Global above.
                // In per-app mode the main inbound receives selected traffic from Zeltun.
                if smart_split {
                    let smart = policy.smart_rules.as_ref().ok_or(ConnectionError::Policy)?;
                    let domains: Vec<_> = smart
                        .domain_suffixes
                        .iter()
                        .map(|v| format!("domain:{v}"))
                        .chain(smart.domain_keywords.iter().map(|v| format!("keyword:{v}")))
                        .collect();
                    let ips: Vec<_> = smart.ipv4_cidrs.iter().chain(&smart.ipv6_cidrs).collect();
                    if !domains.is_empty() {
                        rules.push(json!({"type":"field","inboundTag":[MAIN],"domain":domains,"outboundTag":target}));
                    }
                    if !ips.is_empty() {
                        rules.push(json!({"type":"field","inboundTag":[MAIN],"ip":ips,"outboundTag":target}));
                    }
                    const DIRECT: &str = "idrug-split-smart-direct";
                    rules.push(json!({"type":"field","inboundTag":[MAIN],"network":"tcp,udp","outboundTag":DIRECT}));
                    let outputs = core["outbounds"]
                        .as_array_mut()
                        .ok_or(ConnectionError::Config)?;
                    if outputs.iter().any(|o| o["tag"] == DIRECT) {
                        return Err(ConnectionError::Config);
                    }
                    outputs.push(json!({"tag":DIRECT,"protocol":"freedom","settings":{}}));
                }
            }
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
        if engine == Engine::Xray {
            if endpoints.iter().any(|host| {
                host.trim_matches(['[', ']'])
                    .parse::<std::net::Ipv6Addr>()
                    .is_ok()
            }) {
                return Err(ConnectionError::Policy);
            }
            core["dns"]["queryStrategy"] = json!("UseIPv4");
            if let Some(servers) = core["dns"]["servers"].as_array_mut() {
                for server in servers.iter_mut().filter(|s| s.is_object()) {
                    server["queryStrategy"] = json!("UseIPv4");
                }
            }
            for outbound in core["outbounds"]
                .as_array_mut()
                .ok_or(ConnectionError::Config)?
            {
                if !matches!(
                    outbound["protocol"].as_str(),
                    Some("blackhole" | "dns" | "loopback")
                ) {
                    outbound["streamSettings"]["sockopt"]["domainStrategy"] = json!("ForceIPv4");
                }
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
    pub(crate) fn tun_spec(&self, server_ips: Vec<IpAddr>) -> TunSpec {
        let mut policy = self.policy.clone();
        if policy.split_mode != SplitMode::All {
            // Smart has already been compiled into the unprivileged Xray
            // inbound. The Wintun bridge needs no copy of that rule list.
            policy.website_mode = WebsiteMode::Global;
            policy.smart_rules = None;
        }
        TunSpec {
            port: self.proxy_port,
            probe_port: self.probe_port,
            username: self.auth.username.clone(),
            password: self.auth.password.to_string(),
            policy,
            server_ips,
            imported_direct_dns: self.imported_direct_dns,
            core_engine: self.engine,
        }
    }
}
pub(super) fn expand_resources(document: &mut Value, resources: &Value) -> Result<()> {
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
        let mut seen = HashSet::new();

        for value in list {
            let text = value.as_str().ok_or(ConnectionError::Config)?;
            let expanded: &[Value] = if let Some(code) = text.strip_prefix(prefix) {
                resources[kind][code.to_lowercase()]
                    .as_array()
                    .ok_or(ConnectionError::Config)?
            } else {
                if text.starts_with("ext:") {
                    return Err(ConnectionError::Policy);
                }
                std::slice::from_ref(value)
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
                if seen.insert(text) {
                    result.push(item.clone());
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

// Keep this list aligned with the pinned Xray config. Old inbound tags are
// used solely to remap routing rules before all listeners and logs are replaced.
const XRAY_SECTIONS: &[&str] = &[
    "log",
    "inbounds",
    "outbounds",
    "routing",
    "dns",
    "policy",
    "stats",
    "fakeDns",
    "fakedns",
    "observatory",
    "burstObservatory",
];

pub(super) fn validate_execution_fields(engine: Engine, document: &Value) -> Result<()> {
    let sections = document.as_object().ok_or(ConnectionError::Config)?;
    if engine == Engine::Xray {
        for key in sections.keys() {
            if ["env", "geodata", "api", "metrics", "reverse", "transport"]
                .iter()
                .any(|name| key.eq_ignore_ascii_case(name))
                || (!XRAY_SECTIONS.contains(&key.as_str())
                    && XRAY_SECTIONS
                        .iter()
                        .any(|name| key.eq_ignore_ascii_case(name)))
            {
                return Err(ConnectionError::Config);
            }
        }
        if sections.contains_key("fakeDns") && sections.contains_key("fakedns") {
            return Err(ConnectionError::Config);
        }
    }
    for (name, value) in sections {
        if engine == Engine::Xray
            && (!XRAY_SECTIONS.contains(&name.as_str())
                || matches!(name.as_str(), "log" | "inbounds"))
        {
            continue;
        }
        if unmanaged_setting(value, matches!(name.as_str(), "dns" | "routing" | "route")) {
            return Err(ConnectionError::Policy);
        }
    }
    Ok(())
}

fn unmanaged_setting(value: &Value, rules: bool) -> bool {
    match value {
        Value::Object(object) => object.iter().any(|(key, v)| {
            // Go's JSON decoder also matches case-folded keys. Only two
            // non-ASCII letters fold onto ASCII in Unicode simple folding.
            let folded;
            let name = if key.is_ascii() {
                key.as_str()
            } else {
                folded = key.replace('ſ', "s").replace('K', "k");
                &folded
            };
            let unsafe_tls = (name.eq_ignore_ascii_case("allowInsecure")
                || name.eq_ignore_ascii_case("insecure"))
                && !matches!(v, Value::Bool(false) | Value::Null);
            let unmanaged = [
                "masterKeyLog",
                "keyFile",
                "certificateFile",
                "script",
                "webhook",
            ]
            .iter()
            .any(|reserved| name.eq_ignore_ascii_case(reserved))
                && !v.is_null()
                && v.as_str() != Some("");
            unsafe_tls || unmanaged || unmanaged_setting(v, rules)
        }),
        Value::Array(values) => values.iter().any(|v| unmanaged_setting(v, rules)),
        Value::String(s) if rules => {
            let rule = s.trim_start().strip_prefix('!').unwrap_or(s.trim_start());
            rule.get(..3).is_some_and(|p| p.eq_ignore_ascii_case("ext"))
                && ["ext:", "ext-ip:", "ext-domain:", "ext-site:"]
                    .iter()
                    .any(|prefix| {
                        rule.get(..prefix.len())
                            .is_some_and(|p| p.eq_ignore_ascii_case(prefix))
                    })
        }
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
    pub(super) fn validate(&self) -> Result<()> {
        self.policy.validate()?;
        if self.port == 0
            || self.probe_port == 0
            || self.port == self.probe_port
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
        if self.core_engine != Engine::Xray {
            return Err(ConnectionError::Config);
        }
        Ok(())
    }

    pub fn document(&self) -> Result<Value> {
        self.validate()?;
        let smart = self.policy.website_mode == WebsiteMode::Smart;
        let socks = |tag: &str, port: u16| json!({"tag":tag,"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":port,"users":[{"user":self.username,"pass":self.password}]}]}});
        let mut rules = vec![];
        if self.policy.split_mode == SplitMode::Exclude {
            rules.push(json!({"type":"field","process":self.policy.apps,"outboundTag":"direct"}));
        }
        rules.push(json!({"type":"field","ip":["::/0"],"outboundTag":"block"}));
        // Translate only the adapter's primary UDP resolver to DNS over TCP.
        // Direct app exceptions remain first. The secondary retains native UDP.
        rules.push(json!({"type":"field","ip":[TUN_DNS_PRIMARY],"port":53,"network":"udp","outboundTag":"tunnel-dns-tcp"}));
        rules.push(json!({"type":"field","port":53,"outboundTag":"tunnel-dns"}));
        rules.push(json!({"type":"field","source":[format!("{TUN_V4}/32")],"process":["idrug-desktop.exe","idrug-runtime.exe"],"outboundTag":"health"}));
        if self.policy.block_quic {
            rules.push(json!({"type":"field","network":"udp","port":443,"outboundTag":"block"}));
        }
        if self.policy.allow_lan {
            rules.push(json!({"type":"field","ip":["10.0.0.0/8","172.16.0.0/12","192.168.0.0/16","169.254.0.0/16","fc00::/7","fe80::/10"],"outboundTag":"direct"}));
        }
        if smart {
            let lists = self
                .policy
                .smart_rules
                .as_ref()
                .ok_or(ConnectionError::Policy)?;
            let domains: Vec<_> = lists
                .domain_suffixes
                .iter()
                .map(|s| format!("domain:{s}"))
                .chain(lists.domain_keywords.iter().map(|s| format!("keyword:{s}")))
                .collect();
            let ips: Vec<_> = lists
                .ipv4_cidrs
                .iter()
                .chain(lists.ipv6_cidrs.iter())
                .collect();
            for (key, values) in [("domain", json!(domains)), ("ip", json!(ips))] {
                if values.as_array().is_some_and(|v| !v.is_empty()) {
                    let mut r = json!({"type":"field","outboundTag":"proxy"});
                    r[key] = values;
                    if self.policy.split_mode == SplitMode::Only {
                        r["process"] = json!(self.policy.apps);
                    }
                    rules.push(r);
                }
            }
        } else if self.policy.split_mode == SplitMode::Only {
            rules.push(json!({"type":"field","process":self.policy.apps,"outboundTag":"proxy"}));
        }
        let final_tag = if smart || self.policy.split_mode == SplitMode::Only {
            "direct"
        } else {
            "proxy"
        };
        rules.push(json!({"type":"field","network":"tcp,udp","outboundTag":final_tag}));
        let dns_out = |tag: &str, tcp: bool| {
            let mut settings =
                json!({"rules":[{"action":"return","qType":28,"rCode":0},{"action":"direct"}]});
            if tcp {
                settings["rewriteNetwork"] = json!("tcp");
            }
            json!({"tag":tag,"protocol":"dns","settings":settings,"streamSettings":{"sockopt":{"dialerProxy":"health"}}})
        };
        let document = json!({"log":{"loglevel":"warning"},"inbounds":[{"tag":"tun-in","protocol":"tun","settings":{"name":TUN_NAME,"gateway":["198.18.0.1/30"],"dns":[TUN_DNS_PRIMARY,TUN_DNS_SECONDARY],"mtu":1400,"autoSystemRoutingTable":["0.0.0.0/1","128.0.0.0/1"],"autoOutboundsInterface":""},"sniffing":{"enabled":true,"destOverride":["http","tls","quic"],"routeOnly":true}}],"outbounds":[socks("proxy",self.port),socks("health",self.probe_port),{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"},dns_out("tunnel-dns-tcp",true),dns_out("tunnel-dns",false)],"routing":{"domainStrategy":"AsIs","rules":rules}});
        Ok(document)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn gaming_does_not_inherit_or_mutate_regular_split_rules() {
        for mode in [SplitMode::Only, SplitMode::Exclude, SplitMode::All] {
            for ipv6 in [true, false] {
                let saved = NetworkPolicy {
                    ipv6,
                    split_mode: mode.clone(),
                    apps: vec!["game.exe".into()],
                    website_mode: WebsiteMode::Smart,
                    smart_rules: Some(std::sync::Arc::default()),
                    block_quic: true,
                    ..NetworkPolicy::default()
                };
                let gaming = saved.gaming_full_tunnel();
                assert_eq!(gaming.split_mode, SplitMode::All);
                assert_eq!(gaming.website_mode, WebsiteMode::Global);
                assert!(gaming.apps.is_empty() && gaming.smart_rules.is_none());
                assert!(!gaming.allow_lan && !gaming.block_quic);
                assert!(!gaming.ipv6);
                let endpoint = imported(
                    json!({"outbounds":[{"tag":"gaming","protocol":"hysteria","settings":{"version":2,"address":"vpn.example.com","port":443},"streamSettings":{"network":"hysteria","security":"tls","hysteriaSettings":{"version":2,"auth":"test"}}}]}),
                );
                let plan = Plan::prepare(&endpoint, gaming, 25001, 25002).unwrap();
                let doc = plan.tun_spec(vec![]).document().unwrap();
                let rules = doc["routing"]["rules"].as_array().unwrap();
                assert_eq!(
                    rules.last().unwrap(),
                    &json!({"type":"field","network":"tcp,udp","outboundTag":"proxy"})
                );
                assert!(rules.iter().all(|rule| rule["outboundTag"] != "direct"));
                assert_eq!(saved.split_mode, mode);
                assert_eq!(saved.website_mode, WebsiteMode::Smart);
            }
        }
    }

    #[test]
    fn zeltun_smart_only_routes_matches_to_proxy() {
        let p = imported(
            json!({"outbounds":[{"tag":"p","protocol":"socks","settings":{"servers":[{"address":"example.com","port":1080}]}}]}),
        );
        let policy = NetworkPolicy {
            split_mode: SplitMode::Only,
            apps: vec!["browser.exe".into()],
            website_mode: WebsiteMode::Smart,
            smart_rules: Some(std::sync::Arc::new(SmartRules {
                domain_suffixes: vec!["example.org".into()],
                ..Default::default()
            })),
            ..Default::default()
        };
        let plan = Plan::prepare(&p, policy, 25001, 25002).unwrap();
        let rules = plan.core["routing"]["rules"].as_array().unwrap();
        let main: Vec<_> = rules
            .iter()
            .filter(|r| r["inboundTag"] == json!([MAIN]))
            .collect();
        assert_eq!(main[0]["outboundTag"], "p");
        assert_eq!(main[0]["domain"], json!(["domain:example.org"]));
        assert_eq!(main[1]["outboundTag"], "idrug-split-smart-direct");
    }
    #[test]
    fn smart_cannot_silently_route_everything_direct_on_a_bad_list() {
        assert!(SmartRules::default().validate().is_err());
        let wrong = SmartRules {
            ipv4_cidrs: vec!["::/0".into()],
            ..Default::default()
        };
        assert!(wrong.validate().is_err());
    }
    #[test]
    fn plain_profile_never_defaults_to_a_direct_helper_before_the_proxy() {
        let p = imported(
            json!({"outbounds":[{"protocol":"freedom","tag":"idrug-out-1"},
            {"protocol":"socks","settings":{"servers":[{"address":"localhost","port":9001}]}}]}),
        );
        let plan = Plan::prepare(&p, NetworkPolicy::default(), 25001, 25002).unwrap();
        let tag = &plan.core["outbounds"][1]["tag"];
        assert_ne!(tag, "idrug-out-1");
        for inbound in [MAIN, PROBE] {
            let rule = plan.core["routing"]["rules"]
                .as_array()
                .unwrap()
                .iter()
                .find(|r| r["inboundTag"] == json!([inbound]))
                .unwrap();
            assert_eq!(rule["outboundTag"], *tag);
        }
    }
    #[test]
    fn provider_routing_does_not_depend_on_the_global_smart_endpoint() {
        let p = imported(json!({"outbounds":[{"protocol":"socks","tag":"proxy",
            "settings":{"servers":[{"address":"127.0.0.1","port":9001}]}}],
            "routing":{"rules":[{"type":"field","network":"tcp,udp","outboundTag":"proxy"}]}}));
        let policy = NetworkPolicy {
            website_mode: WebsiteMode::Smart,
            ..Default::default()
        }
        .for_profile(&p);
        assert_eq!(policy.website_mode, WebsiteMode::Global);
        assert!(policy.smart_rules.is_none());
        let plan = Plan::prepare(&p, policy, 25001, 25002).unwrap();
        assert_eq!(
            plan.core["routing"]["rules"]
                .as_array()
                .unwrap()
                .last()
                .unwrap()["network"],
            "tcp,udp"
        );
    }
    #[test]
    fn smart_rules_accept_large_official_lists_with_a_bounded_total() {
        let mut rules = SmartRules {
            domain_suffixes: vec!["example.org".into(); 75_000],
            ipv4_cidrs: vec!["192.0.2.0/24".into(); 75_000],
            ..Default::default()
        };
        assert!(rules.validate().is_ok());
        rules.domain_suffixes.resize(175_001, "example.org".into());
        assert!(rules.validate().is_err());
    }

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
        for (actual, original) in p.core["outbounds"]
            .as_array()
            .unwrap()
            .iter()
            .zip(&outbounds)
        {
            assert_eq!(actual["settings"], original["settings"]);
            assert_eq!(
                actual["streamSettings"]["sockopt"]["domainStrategy"],
                "ForceIPv4"
            );
        }
        assert_eq!(p.core["dns"]["servers"], doc["dns"]["servers"]);
        assert_eq!(p.core["dns"]["queryStrategy"], "UseIPv4");
        assert_eq!(p.core["policy"], doc["policy"]);
        assert_eq!(p.core["routing"]["balancers"], doc["routing"]["balancers"]);
        let copied = &p.core["routing"]["rules"][0];
        assert_eq!(copied["inboundTag"], json!([PROBE]));
        assert_eq!(copied["outboundTag"], "p3");
        assert_eq!(copied["domain"], json!(["domain:example.org"]));
        assert_eq!(p.core["routing"]["rules"][1]["balancerTag"], "automatic");
        assert_eq!(p.core["routing"]["rules"][2], doc["routing"]["rules"][0]);
        assert!(p.core["inbounds"]
            .as_array()
            .unwrap()
            .iter()
            .all(|i| i["listen"] == "127.0.0.1" && i["settings"]["auth"] == "password"));
        assert!(!format!("{p:?}").contains(&p.auth.password.to_string()));
    }
    #[test]
    fn single_probe_target_uses_fallback_and_keeps_provider_table_intact() {
        let rules = json!([
            {"type":"field","domain":["domain:test.example"],"ruleTag":"service","balancerTag":"eu"},
            {"type":"field","ip":["192.0.2.0/24"],"outboundTag":"direct"},
            {"type":"field","ip":["203.0.113.0/24"],"balancerTag":"eu"}
        ]);
        let doc = json!({
            "outbounds":[{"protocol":"socks","tag":"p","settings":{"servers":[{"address":"127.0.0.1","port":9}]}},{"protocol":"freedom","tag":"direct"}],
            "routing":{"domainStrategy":"IPOnDemand","balancers":[{"tag":"eu","selector":["p"]}],"rules":rules}
        });
        let prepared = Plan::prepare(
            &imported(doc.clone()),
            NetworkPolicy::default(),
            25001,
            25002,
        )
        .unwrap();
        let emitted = prepared.core["routing"]["rules"].as_array().unwrap();
        assert_eq!(
            emitted[0],
            json!({"type":"field","inboundTag":[PROBE],"balancerTag":"eu"})
        );
        assert_eq!(&emitted[1..], rules.as_array().unwrap());
        let mut side_effect = doc;
        side_effect["routing"]["rules"][0]["webhook"] = json!({"url":"https://local.example/"});
        // Provider rules still keep their ordering. An outbound callback is
        // never copied into the synthetic verification path or executed.
        assert!(matches!(
            Plan::prepare(
                &imported(side_effect),
                NetworkPolicy::default(),
                25001,
                25002
            ),
            Err(ConnectionError::Policy)
        ));
    }

    #[test]
    fn only_managed_sections_and_listeners_are_executed() {
        let doc = json!({"name":"test","metadata":{"id":"local"},"log":{"level":"info"},
            "inbounds":[{"protocol":"http","port":8080}],
            "outbounds":[{"protocol":"socks","tag":"p","settings":{"servers":[{"address":"example.test","port":443}]}}]});
        for key in [
            "API",
            "Reverse",
            "geodata",
            "Transport",
            "env",
            "metrics",
            "InBounds",
            "LOG",
            "DNS",
        ] {
            let mut bad = doc.clone();
            bad[key] = json!({});
            assert!(
                matches!(
                    Plan::prepare(&imported(bad), NetworkPolicy::default(), 25001, 25002),
                    Err(ConnectionError::Config)
                ),
                "{key}"
            );
        }
        let profile = imported(doc);
        let plan = Plan::prepare(&profile, NetworkPolicy::default(), 25001, 25002).unwrap();
        assert_eq!(profile.backend_document()["metadata"]["id"], "local");
        assert!(plan.core.get("metadata").is_none());
        assert_eq!(plan.core["log"], json!({"loglevel":"warning"}));
        let inbounds = plan.core["inbounds"].as_array().unwrap();
        assert_eq!(inbounds.len(), 2);
        assert!(inbounds.iter().all(|i| i["listen"] == "127.0.0.1"
            && i["settings"]["auth"] == "password"
            && i["protocol"] == "socks"));
    }

    #[test]
    fn no_external_files_scripts_or_weak_tls_from_imports() {
        for settings in [
            json!({"AllowInsecure":true}),
            json!({"insecure":"true"}),
            json!({"masterKeyLog":"local"}),
            json!({"cErTificateFile":"local"}),
            json!({"keyFile":"local"}),
            json!({"script":"unused"}),
            json!({"webhook":{}}),
        ] {
            let doc = json!({"outbounds":[{"protocol":"hysteria","settings":{"address":"example.test","port":443},
                "streamSettings":{"tlsSettings":settings}}]});
            assert!(matches!(
                Plan::prepare(&imported(doc), NetworkPolicy::default(), 25001, 25002),
                Err(ConnectionError::Policy)
            ));
        }
        for item in [
            "ext:local:group",
            "ext-ip:local:group",
            "ext-site:local:group",
            "ext-domain:local:group",
        ] {
            assert!(unmanaged_setting(&json!({"domain":[item]}), true));
        }
        assert!(!unmanaged_setting(
            &json!({"allowInsecure":false,"domain":["geosite:ru","domain:site.test"]}),
            true
        ));
    }

    #[test]
    fn xray_health_routes_follow_matching_proxy_groups_without_adding_direct_routes() {
        let doc = json!({
            "inbounds": [{"tag":"provider-socks","protocol":"socks","listen":"127.0.0.1","port":10808}],
            "outbounds": [
                {"tag":"direct", "protocol":"freedom"},
                {"tag":"reserve", "protocol":"socks", "settings":{"servers":[{"address":"reserve.example","port":443}]}},
                {"tag":"preferred", "protocol":"socks", "settings":{"servers":[{"address":"preferred.example","port":443}]}}
            ],
            "routing": {
                "balancers": [
                    {"tag":"fallback-group","selector":["reserve"]},
                    {"tag":"preferred-group","selector":["preferred"]}
                ],
                "rules": [
                    {"type":"field","outboundTag":"direct","domain":["domain:local.example"]},
                    {"type":"field","ruleTag":"provider-preferred","balancerTag":"preferred-group","inboundTag":["provider-socks"],"domain":["domain:cp.cloudflare.com"]}
                ]
            }
        });
        let plan = Plan::prepare(&imported(doc), NetworkPolicy::default(), 25001, 25002).unwrap();
        let rules = plan.core["routing"]["rules"].as_array().unwrap();
        assert_eq!(rules.len(), 4);
        assert_eq!(rules[0]["balancerTag"], "preferred-group");
        assert_eq!(rules[0]["inboundTag"], json!([PROBE]));
        assert!(rules[0].get("ruleTag").is_none());
        assert_eq!(rules[1]["balancerTag"], "fallback-group");
        assert_eq!(rules[2]["outboundTag"], "direct");
        assert_eq!(rules[3]["inboundTag"], json!([MAIN]));
        assert_eq!(rules[3]["ruleTag"], "provider-preferred");
    }
    #[test]
    fn mixed_probe_table_keeps_shadowing_order_and_only_folds_the_tail() {
        let mut doc = json!({
            "outbounds":[{"tag":"default","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":9}]}},
                         {"tag":"service","protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":10}]}}]
        });
        for (targets, retained) in [
            (vec!["default", "service", "default", "default"], 2),
            (vec!["service", "default", "service"], 3),
            (vec!["service", "service"], 2),
            (vec!["default", "default"], 0),
            (vec![], 0),
        ] {
            let origins: Vec<_> = targets.iter().enumerate().map(|(index,tag)| {
                json!({"type":"field","outboundTag":tag,"domain":["domain:shared.example",format!("full:{index}.example")]})
            }).collect();
            doc["routing"] = json!({"rules":origins});
            let plan = Plan::prepare(
                &imported(doc.clone()),
                NetworkPolicy::default(),
                25001,
                25002,
            )
            .unwrap();
            let rules = plan.core["routing"]["rules"].as_array().unwrap();
            assert_eq!(&rules[retained + 1..], origins.as_slice());
            for (index, rule) in rules[..retained].iter().enumerate() {
                assert_eq!(rule["outboundTag"], origins[index]["outboundTag"]);
                assert_eq!(rule["domain"], origins[index]["domain"]);
                assert_eq!(rule["inboundTag"], json!([PROBE]));
            }
            assert_eq!(
                rules[retained],
                json!({"type":"field","inboundTag":[PROBE],"outboundTag":"default"})
            );
        }
    }
    #[test]
    fn tun_policy_has_separate_health_route_and_preserves_dns_policy() {
        let p=Plan::prepare(&imported(json!({"dns":{"servers":["localhost"]},"outbounds":[{"protocol":"socks","tag":"p","settings":{"servers":[{"address":"example.com","port":443}]}}]})),NetworkPolicy::default(),25001,25002).unwrap();
        let spec = p.tun_spec(vec![]);
        let doc = spec.document().unwrap();
        assert_eq!(doc["inbounds"][0]["protocol"], "tun");
        assert_eq!(doc["outbounds"][1]["settings"]["servers"][0]["port"], 25002);
        assert_eq!(p.core["dns"]["servers"], json!(["localhost"]));
        assert_eq!(
            doc["inbounds"][0]["settings"]["dns"],
            json!(["1.1.1.1", "1.0.0.1"])
        );
        let rules = doc["routing"]["rules"].as_array().unwrap();
        let dns = rules
            .iter()
            .position(|r| r["outboundTag"] == "tunnel-dns-tcp")
            .unwrap();
        let health = rules
            .iter()
            .position(|r| r["outboundTag"] == "health")
            .unwrap();
        assert!(dns < health);
        assert_eq!(rules[dns]["ip"], json!(["1.1.1.1"]));
        assert_eq!(rules[dns]["network"], "udp");
        assert_eq!(rules[dns]["port"], 53);
        let forward = doc["outbounds"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["tag"] == "tunnel-dns-tcp")
            .unwrap();
        assert_eq!(
            forward["streamSettings"]["sockopt"]["dialerProxy"],
            "health"
        );
        assert!(!doc["routing"]["rules"]
            .as_array()
            .unwrap()
            .iter()
            .any(|rule| {
                rule["outboundTag"] == "direct"
                    && rule["process"]
                        .as_array()
                        .is_some_and(|names| names.iter().any(|name| name == "idrug-desktop.exe"))
            }));
        let mut invalid = serde_json::to_value(&spec).unwrap();
        invalid["executable"] = json!("cmd.exe");
        assert!(serde_json::from_value::<TunSpec>(invalid).is_err());
    }
    #[test]
    fn wsl_only_preferences_migrate_to_whole_computer() {
        let mut policy: NetworkPolicy = serde_json::from_value(json!({
            "apps": ["WSL.exe"], "split_mode": "only", "wsl_http_port": 18009
        }))
        .unwrap();
        policy.remove_legacy_wsl();
        assert_eq!(policy.split_mode, SplitMode::All);
        assert!(policy.apps.is_empty());
        assert!(policy.validate().is_ok());
        assert!(serde_json::to_value(policy)
            .unwrap()
            .get("wsl_http_port")
            .is_none());

        let mut mixed = NetworkPolicy {
            apps: vec!["wsl.exe".into(), "firefox.exe".into()],
            split_mode: SplitMode::Only,
            ..NetworkPolicy::default()
        };
        mixed.remove_legacy_wsl();
        assert_eq!(mixed.split_mode, SplitMode::Only);
        assert_eq!(mixed.apps, ["firefox.exe"]);
    }
    #[test]
    fn application_selection_preserves_names_but_rejects_non_local_or_ambiguous_paths() {
        for s in [
            "game.exe",
            r"C:\Program Files\игра.EXE",
            r"D:\Games, Inc\🎮.exe",
        ] {
            assert!(NetworkPolicy::valid_application(s), "{s}");
        }
        for s in [
            r"\\host\share\x.exe",
            r"\\?\C:\x.exe",
            r"\\.\pipe\x.exe",
            r"C:\a\..\x.exe",
            r"folder\x.exe",
            r"C:\x:error.exe",
            r"D:\A\wsl.EXE",
            r"D:\nul.exe",
            r"*.exe",
            "a;test.exe",
            "X:game.exe",
            "x.exe\n",
            "x.dll",
            "a.exe,game.exe",
            r"C:\dir.\file.exe",
        ] {
            assert!(!NetworkPolicy::valid_application(s), "{s}");
        }
        assert_eq!(
            NetworkPolicy::application_name(r"C:\Apps\игра.exe"),
            "игра.exe"
        );
        assert!(NetworkPolicy::is_wsl_app(r"C:\Windows\System32\WSL.exe"));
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
    fn shared_and_inline_domains_deduplicate_in_first_match_order_per_rule() {
        let resources = json!({"domain":{"group":["full:b.test","full:a.test","full:b.test"]}});
        let mut doc = json!({"routing":{"rules":[{"domain":["full:a.test","geosite:GROUP","full:c.test"]},{"domain":["geosite:group"]}]}});
        expand_resources(&mut doc, &resources).unwrap();
        assert_eq!(
            doc["routing"]["rules"][0]["domain"],
            json!(["full:a.test", "full:b.test", "full:c.test"])
        );
        assert_eq!(
            doc["routing"]["rules"][1]["domain"],
            json!(["full:b.test", "full:a.test"])
        );
    }
    #[test]
    fn excluded_apps_go_direct_before_vpn_filters() {
        let profile =
            idrug_core::subscription::parse_proxy_uri("socks5://example.com:1080").unwrap();
        let policy = NetworkPolicy {
            split_mode: SplitMode::Exclude,
            apps: vec!["game.exe".into()],
            block_quic: true,
            ..NetworkPolicy::default()
        };
        let plan = Plan::prepare(&profile, policy, 25001, 25002).unwrap();
        let doc = plan.tun_spec(vec![]).document().unwrap();
        let rules = doc["routing"]["rules"].as_array().unwrap();
        let bypass = rules
            .iter()
            .position(|r| r["process"] == json!(["game.exe"]) && r["outboundTag"] == "direct")
            .unwrap();
        for filter in [
            json!({"ip":["::/0"]}),
            json!({"port":53}),
            json!({"port":443}),
        ] {
            let index = rules
                .iter()
                .position(|r| filter.as_object().unwrap().iter().all(|(k, v)| &r[k] == v))
                .unwrap();
            assert!(bypass < index);
        }
    }
    #[test]
    fn legacy_ipv6_setting_cannot_enable_ipv6_or_add_a_gateway() {
        let p = idrug_core::subscription::parse_proxy_uri("socks5://example.com:1080").unwrap();
        let plan = Plan::prepare(
            &p,
            NetworkPolicy {
                ipv6: true,
                ..NetworkPolicy::default()
            },
            25001,
            25002,
        )
        .unwrap();
        let doc = plan.tun_spec(vec![]).document().unwrap();
        assert_eq!(
            doc["inbounds"][0]["settings"]["gateway"],
            json!(["198.18.0.1/30"])
        );
        let rules = doc["routing"]["rules"].as_array().unwrap();
        let reject = rules
            .iter()
            .position(|r| r["ip"] == json!(["::/0"]) && r["outboundTag"] == "block")
            .unwrap();
        let health = rules
            .iter()
            .position(|r| r["outboundTag"] == "health")
            .unwrap();
        assert!(
            reject < health,
            "IPv6 must be blocked before generic health and routing exceptions"
        );
    }
}
