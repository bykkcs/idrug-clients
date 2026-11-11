use crate::config::{self, ImportedProfile, MAX_IMPORT_BYTES, MAX_PROFILES};
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD, URL_SAFE, URL_SAFE_NO_PAD},
    Engine,
};
use serde_json::{json, Value};
use sha1::{Digest, Sha1};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
};
use thiserror::Error;
use url::Url;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum SubscriptionError {
    #[error("Некорректный формат подключения")]
    Invalid,
    #[error("Импорт превышает допустимый размер")]
    TooLarge,
    #[error("Не поддерживается указанный транспорт или защита")]
    Unsupported,
}

#[derive(Clone)]
pub struct AwgProfile {
    pub name: String,
    pub host: String,
    pub port: u16,
    ini: String,
}
impl AwgProfile {
    pub fn backend_ini(&self) -> &str {
        &self.ini
    }
}
impl fmt::Debug for AwgProfile {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("AwgProfile")
            .field("ini", &"[redacted]")
            .finish()
    }
}

#[derive(Clone, Debug)]
pub enum Profile {
    Json(ImportedProfile),
    Awg(AwgProfile),
}
impl Profile {
    pub fn primary_endpoint(&self) -> Option<(String, u16)> {
        match self {
            Profile::Awg(awg) => Some((awg.host.clone(), awg.port)),
            Profile::Json(json) => json.primary_endpoint(),
        }
    }
}
#[derive(Debug)]
pub struct Batch {
    pub profiles: Vec<Profile>,
    pub rejected: usize,
}

pub fn parse_subscription(bytes: &[u8]) -> Result<Batch, SubscriptionError> {
    if bytes.len() > MAX_IMPORT_BYTES {
        return Err(SubscriptionError::TooLarge);
    }
    let raw = std::str::from_utf8(bytes)
        .map_err(|_| SubscriptionError::Invalid)?
        .trim_start_matches('\u{feff}')
        .trim();
    if raw.is_empty() {
        return Err(SubscriptionError::Invalid);
    }
    if raw.starts_with("[Interface]") || raw.starts_with("[Device]") {
        return Ok(Batch {
            profiles: vec![Profile::Awg(parse_awg_ini(raw, "AmneziaWG")?)],
            rejected: 0,
        });
    }
    let decoded;
    let body = if !raw.starts_with(['{', '[']) && !raw.contains("://") {
        decoded = decode64(raw)
            .and_then(|v| String::from_utf8(v).ok())
            .ok_or(SubscriptionError::Invalid)?;
        decoded.trim()
    } else {
        raw
    };
    let mut batch = Batch {
        profiles: vec![],
        rejected: 0,
    };
    if body.starts_with(['{', '[']) {
        let root: Value = serde_json::from_str(body).map_err(|_| SubscriptionError::Invalid)?;
        let resources = if root["type"] == "idrug-full-profiles" {
            if root["version"] != 1 || !root["resources"].is_object() {
                return Err(SubscriptionError::Invalid);
            }
            Some(std::sync::Arc::new(root["resources"].clone()))
        } else {
            None
        };
        let entries = if resources.is_some() {
            root["profiles"]
                .as_array()
                .cloned()
                .ok_or(SubscriptionError::Invalid)?
        } else {
            match root {
                Value::Array(v) => v,
                v => vec![v],
            }
        };
        if entries.len() > MAX_PROFILES {
            return Err(SubscriptionError::TooLarge);
        }
        for entry in entries {
            if let Some(line) = entry.as_str() {
                add_line(line, &mut batch);
            } else if entry
                .get("type")
                .and_then(Value::as_str)
                .is_some_and(|s| s.eq_ignore_ascii_case("amneziawg"))
            {
                if let Some(servers) = entry.get("servers").and_then(Value::as_array) {
                    if servers.len() > MAX_PROFILES {
                        return Err(SubscriptionError::TooLarge);
                    }
                    for server in servers {
                        match parse_awg_ini(
                            server["config"].as_str().unwrap_or(""),
                            server["name"].as_str().unwrap_or("AmneziaWG"),
                        ) {
                            Ok(p) => batch.profiles.push(Profile::Awg(p)),
                            Err(_) => batch.rejected += 1,
                        }
                    }
                } else {
                    batch.rejected += 1;
                }
            } else {
                let data = serde_json::to_vec(&entry).expect("JSON value");
                match config::import_json(&data) {
                    Ok(result) => {
                        batch.profiles.extend(result.profiles.into_iter().map(|p| {
                            Profile::Json(if let Some(resources) = &resources {
                                p.with_resources(resources.clone())
                            } else {
                                p
                            })
                        }));
                        batch.rejected += result.issues.len();
                    }
                    Err(_) => batch.rejected += 1,
                }
            }
            if batch.profiles.len() > MAX_PROFILES {
                return Err(SubscriptionError::TooLarge);
            }
        }
    } else {
        let lines: Vec<_> = body
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .collect();
        if lines.len() > 2000 {
            return Err(SubscriptionError::TooLarge);
        }
        for line in lines {
            add_line(line, &mut batch);
            if batch.profiles.len() > MAX_PROFILES {
                return Err(SubscriptionError::TooLarge);
            }
        }
    }
    let mut seen = BTreeSet::new();
    batch.profiles.retain(|profile| {
        seen.insert(match profile {
            Profile::Json(p) => p.summary().id.clone(),
            Profile::Awg(p) => format!("awg:{}", p.ini),
        })
    });
    Ok(batch)
}

fn decode64(value: &str) -> Option<Vec<u8>> {
    let compact: String = value.chars().filter(|c| !c.is_whitespace()).collect();
    STANDARD
        .decode(&compact)
        .or_else(|_| STANDARD_NO_PAD.decode(&compact))
        .or_else(|_| URL_SAFE.decode(&compact))
        .or_else(|_| URL_SAFE_NO_PAD.decode(&compact))
        .ok()
}
fn add_line(line: &str, batch: &mut Batch) {
    let parsed = if line.to_ascii_lowercase().starts_with("vless://") {
        parse_vless(line).map(Profile::Json)
    } else if ["trojan://", "ss://", "socks://", "socks5://"]
        .iter()
        .any(|prefix| line.to_ascii_lowercase().starts_with(prefix))
    {
        parse_proxy_uri(line).map(Profile::Json)
    } else if line.to_ascii_lowercase().starts_with("amneziawg://")
        || line.to_ascii_lowercase().starts_with("awg://")
    {
        parse_awg_uri(line).map(Profile::Awg)
    } else {
        Err(SubscriptionError::Unsupported)
    };
    match parsed {
        Ok(p) => batch.profiles.push(p),
        Err(_) => batch.rejected += 1,
    }
}

pub fn parse_vless(raw: &str) -> Result<ImportedProfile, SubscriptionError> {
    if raw.len() > 8192 {
        return Err(SubscriptionError::TooLarge);
    }
    let url = Url::parse(raw).map_err(|_| SubscriptionError::Invalid)?;
    if url.scheme() != "vless" || url.password().is_some() {
        return Err(SubscriptionError::Invalid);
    }
    let address = url
        .host_str()
        .filter(|s| !s.is_empty() && s.len() <= 253)
        .ok_or(SubscriptionError::Invalid)?
        .trim_matches(['[', ']']);
    let port = url.port().unwrap_or(443);
    if port == 0 {
        return Err(SubscriptionError::Invalid);
    }
    let id = percent_encoding::percent_decode_str(url.username())
        .decode_utf8()
        .map_err(|_| SubscriptionError::Invalid)?;
    let id = normalize_id(&id)?;
    let mut query = BTreeMap::new();
    for (k, v) in url.query_pairs() {
        if query.insert(k.to_string(), v.to_string()).is_some() {
            return Err(SubscriptionError::Invalid);
        }
    }
    let get = |names: &[&str], default: &str| -> String {
        names
            .iter()
            .find_map(|n| query.get(*n))
            .cloned()
            .unwrap_or_else(|| default.into())
    };
    let net = get(&["type", "network"], "tcp").to_lowercase();
    let network = match net.as_str() {
        "tcp" | "raw" => "raw",
        "websocket" | "ws" => "ws",
        "xhttp" => "xhttp",
        "grpc" => "grpc",
        "http-upgrade" | "httpupgrade" => "httpupgrade",
        _ => return Err(SubscriptionError::Unsupported),
    };
    let security = get(&["security"], "none").to_lowercase();
    if !matches!(security.as_str(), "none" | "tls" | "reality") {
        return Err(SubscriptionError::Unsupported);
    }
    let host = get(&["host"], "");
    let sni = get(&["sni", "serverName"], &host);
    let path = get(&["path"], "/");
    let mode = get(&["mode"], "auto");
    let fingerprint = get(&["fp", "fingerprint"], "chrome");
    let mut stream = json!({"network":network,"security":security,"sockopt":{"tcpKeepAliveIdle":15,"tcpKeepAliveInterval":10,"tcpUserTimeout":15000}});
    match security.as_str() {
        "reality" => {
            let key = get(&["pbk", "publicKey"], "");
            if key.is_empty() || sni.is_empty() {
                return Err(SubscriptionError::Invalid);
            }
            stream["realitySettings"] = json!({"serverName":sni,"publicKey":key,"fingerprint":fingerprint,"shortId":get(&["sid","shortId"],""),"spiderX":get(&["spx","spiderX"],"/")});
        }
        "tls" => {
            let mut tls = json!({"serverName":if sni.is_empty(){address}else{&sni},"fingerprint":fingerprint});
            let alpn = get(&["alpn"], "");
            if !alpn.is_empty() {
                tls["alpn"] = json!(alpn
                    .split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .take(8)
                    .collect::<Vec<_>>());
            }
            stream["tlsSettings"] = tls;
        }
        _ => {}
    }
    match network {
        "raw" => stream["rawSettings"] = json!({"header":{"type":"none"}}),
        "ws" => {
            stream["wsSettings"] = json!({"path":path,"headers":if host.is_empty(){json!({})}else{json!({"Host":host})}})
        }
        "grpc" => {
            stream["grpcSettings"] = json!({"serviceName":get(&["serviceName","service_name"],&path).trim_start_matches('/'),"authority":get(&["authority","host"],""),"multiMode":mode=="multi"})
        }
        "httpupgrade" => stream["httpupgradeSettings"] = json!({"path":path,"host":host}),
        "xhttp" => {
            let mut settings = json!({"path":path,"host":host,"mode":mode});
            if let Some(extra) = query.get("extra") {
                if extra.len() > 16384 {
                    return Err(SubscriptionError::TooLarge);
                }
                let value: Value =
                    serde_json::from_str(extra).map_err(|_| SubscriptionError::Invalid)?;
                if !value.is_object() {
                    return Err(SubscriptionError::Invalid);
                }
                settings["extra"] = value;
            }
            let extra = settings
                .as_object_mut()
                .expect("settings object")
                .entry("extra")
                .or_insert(json!({}));
            let object = extra.as_object_mut().ok_or(SubscriptionError::Invalid)?;
            for key in [
                "downloadSettings",
                "noGRPCHeader",
                "noSSEHeader",
                "scMaxBufferedPosts",
                "scMaxEachPostBytes",
                "scMinPostsIntervalMs",
                "scStreamUpServerSecs",
                "seqKey",
                "seqPlacement",
                "serverMaxHeaderBytes",
                "sessionIDKey",
                "sessionIDLength",
                "sessionIDPlacement",
                "sessionIDTable",
                "sessionKey",
                "sessionPlacement",
                "uplinkChunkSize",
                "uplinkDataKey",
                "uplinkDataPlacement",
                "uplinkHTTPMethod",
                "xPaddingBytes",
                "xPaddingHeader",
                "xPaddingKey",
                "xPaddingMethod",
                "xPaddingObfsMode",
                "xPaddingPlacement",
                "xmux",
            ] {
                if object.contains_key(key) {
                    continue;
                }
                if let Some(raw) = query.get(key) {
                    if raw.len() > 4096 {
                        return Err(SubscriptionError::TooLarge);
                    }
                    let value = serde_json::from_str(raw).unwrap_or_else(|_| json!(raw));
                    object.insert(key.into(), value);
                }
            }
            stream["xhttpSettings"] = settings;
        }
        _ => unreachable!(),
    }
    let mut user = json!({"id":id,"encryption":get(&["encryption"],"none")});
    let flow = get(&["flow"], "");
    if !flow.is_empty() {
        user["flow"] = json!(flow);
    }
    let name = percent_encoding::percent_decode_str(url.fragment().unwrap_or(address))
        .decode_utf8()
        .map_err(|_| SubscriptionError::Invalid)?
        .into_owned();
    let doc = json!({"remarks":name,"log":{"loglevel":"warning"},"inbounds":[],"outbounds":[
        {"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":address,"port":port,"users":[user]}]},"streamSettings":stream},
        {"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}],"routing":{"domainStrategy":"AsIs","rules":[]}});
    config::import_json(&serde_json::to_vec(&doc).expect("JSON value"))
        .map_err(|_| SubscriptionError::Invalid)?
        .profiles
        .into_iter()
        .next()
        .ok_or(SubscriptionError::Invalid)
}

/// SIP002 Shadowsocks, Trojan TLS and authenticated SOCKS. URI secrets never
/// appear in errors; native core validation remains mandatory before execution.
pub fn parse_proxy_uri(raw: &str) -> Result<ImportedProfile, SubscriptionError> {
    if raw.len() > 16384 {
        return Err(SubscriptionError::TooLarge);
    }
    let mut text = raw.to_owned();
    if let Some(body) = raw.strip_prefix("ss://") {
        if !body.split('#').next().unwrap_or("").contains('@') {
            let (encoded, name) = body.split_once('#').unwrap_or((body, "Shadowsocks"));
            let decoded = decode64(encoded)
                .and_then(|b| String::from_utf8(b).ok())
                .ok_or(SubscriptionError::Invalid)?;
            text = format!("ss://{decoded}#{name}");
        }
    }
    let url = Url::parse(&text).map_err(|_| SubscriptionError::Invalid)?;
    let host = url
        .host_str()
        .filter(|h| !h.is_empty() && h.len() <= 253)
        .ok_or(SubscriptionError::Invalid)?
        .trim_matches(['[', ']']);
    let port = url
        .port()
        .unwrap_or(if url.scheme() == "trojan" { 443 } else { 1080 });
    if port == 0 {
        return Err(SubscriptionError::Invalid);
    }
    let decode = |s: &str| {
        percent_encoding::percent_decode_str(s)
            .decode_utf8()
            .map(|s| s.into_owned())
            .map_err(|_| SubscriptionError::Invalid)
    };
    let user = decode(url.username())?;
    let password = decode(url.password().unwrap_or(""))?;
    let mut query = BTreeMap::new();
    for (k, v) in url.query_pairs() {
        if query.insert(k.into_owned(), v.into_owned()).is_some() {
            return Err(SubscriptionError::Invalid);
        }
    }
    if query.contains_key("plugin")
        || query
            .get("allowInsecure")
            .is_some_and(|v| v != "0" && v != "false")
        || query
            .get("security")
            .is_some_and(|v| v != "tls" && url.scheme() == "trojan")
    {
        return Err(SubscriptionError::Unsupported);
    }
    let mut outbound = match url.scheme() {
        "trojan" => {
            if user.is_empty() || !password.is_empty() {
                return Err(SubscriptionError::Invalid);
            }
            // Reuse the VLESS transport builder for WS/gRPC/XHTTP/TLS options.
            let mut transport = Url::parse(&format!(
                "vless://00000000-0000-4000-8000-000000000001@{}:{port}",
                if host.contains(':') {
                    format!("[{host}]")
                } else {
                    host.into()
                }
            ))
            .map_err(|_| SubscriptionError::Invalid)?;
            transport.set_query(url.query());
            if !query.contains_key("security") {
                transport.query_pairs_mut().append_pair("security", "tls");
            }
            let p = parse_vless(transport.as_str())?;
            json!({"tag":"proxy","protocol":"trojan","settings":{"servers":[{"address":host,"port":port,"password":user}]},"streamSettings":p.backend_document()["outbounds"][0]["streamSettings"]})
        }
        "ss" => {
            let credential = if url.password().is_some() {
                format!("{user}:{password}")
            } else {
                decode64(&user)
                    .and_then(|b| String::from_utf8(b).ok())
                    .ok_or(SubscriptionError::Invalid)?
            };
            let (method, password) = credential
                .split_once(':')
                .ok_or(SubscriptionError::Invalid)?;
            if password.is_empty()
                || !matches!(
                    method,
                    "aes-128-gcm"
                        | "aes-256-gcm"
                        | "chacha20-poly1305"
                        | "chacha20-ietf-poly1305"
                        | "2022-blake3-aes-128-gcm"
                        | "2022-blake3-aes-256-gcm"
                        | "2022-blake3-chacha20-poly1305"
                )
            {
                return Err(SubscriptionError::Unsupported);
            }
            json!({"tag":"proxy","protocol":"shadowsocks","settings":{"servers":[{"address":host,"port":port,"method":method,"password":password}]}})
        }
        "socks" | "socks5" => {
            let mut server = json!({"address":host,"port":port});
            if !user.is_empty() {
                server["users"] = json!([{"user":user,"pass":password}]);
            }
            json!({"tag":"proxy","protocol":"socks","settings":{"servers":[server]}})
        }
        _ => return Err(SubscriptionError::Unsupported),
    };
    // Native Xray supports both spellings; keep the canonical AEAD name.
    if outbound["settings"]["servers"][0]["method"] == "chacha20-poly1305" {
        outbound["settings"]["servers"][0]["method"] = json!("chacha20-ietf-poly1305");
    }
    let name = decode(url.fragment().unwrap_or(host))?;
    let document = json!({"remarks":name,"outbounds":[outbound,{"tag":"direct","protocol":"freedom"},{"tag":"block","protocol":"blackhole"}],"routing":{"rules":[]}});
    config::import_json(&serde_json::to_vec(&document).map_err(|_| SubscriptionError::Invalid)?)
        .map_err(|_| SubscriptionError::Invalid)?
        .profiles
        .into_iter()
        .next()
        .ok_or(SubscriptionError::Invalid)
}

fn normalize_id(value: &str) -> Result<String, SubscriptionError> {
    let compact = value.replace('-', "");
    let uuid_shape = value.len() == 32
        || (value.len() == 36
            && [8, 13, 18, 23]
                .into_iter()
                .all(|i| value.as_bytes()[i] == b'-'));
    let bytes =
        if uuid_shape && compact.len() == 32 && compact.bytes().all(|b| b.is_ascii_hexdigit()) {
            (0..32)
                .step_by(2)
                .map(|i| u8::from_str_radix(&compact[i..i + 2], 16).expect("hex checked"))
                .collect::<Vec<_>>()
        } else if !value.is_empty() && value.len() <= 30 {
            let mut hash = Sha1::new();
            hash.update([0u8; 16]);
            hash.update(value.as_bytes());
            let mut b = hash.finalize()[..16].to_vec();
            b[6] = (b[6] & 15) | 0x50;
            b[8] = (b[8] & 63) | 0x80;
            b
        } else {
            return Err(SubscriptionError::Invalid);
        };
    let hex = bytes.iter().map(|b| format!("{b:02x}")).collect::<String>();
    Ok(format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    ))
}

pub fn parse_awg_uri(raw: &str) -> Result<AwgProfile, SubscriptionError> {
    if raw.len() > 96 * 1024 {
        return Err(SubscriptionError::TooLarge);
    }
    let rest = raw.split_once("://").ok_or(SubscriptionError::Invalid)?.1;
    let (encoded, name) = rest.split_once('#').unwrap_or((rest, "AmneziaWG"));
    let ini = decode64(encoded)
        .and_then(|b| String::from_utf8(b).ok())
        .ok_or(SubscriptionError::Invalid)?;
    let name = percent_encoding::percent_decode_str(name)
        .decode_utf8()
        .map_err(|_| SubscriptionError::Invalid)?;
    parse_awg_ini(&ini, &name)
}

pub fn parse_awg_ini(raw: &str, name: &str) -> Result<AwgProfile, SubscriptionError> {
    if raw.len() > 65536 || raw.contains('\0') {
        return Err(SubscriptionError::TooLarge);
    }
    let mut section = "";
    let mut seen_sections = BTreeSet::new();
    let mut fields = BTreeMap::new();
    let mut ini = String::new();
    const INTERFACE:&str="PrivateKey Address DNS MTU Jc Jmin Jmax S1 S2 S3 S4 H1 H2 H3 H4 HeaderProtectionKey ContentPaddingAddition RekeyAfterTime RekeyTimeout RejectAfterTime KeepaliveTimeout MaxHandshakeAttempts RandomTrailers DisableCookies I1 I2 I3 I4 I5";
    const PEER: &str = "PublicKey PresharedKey AllowedIPs Endpoint PersistentKeepalive";
    for line in raw
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.starts_with('#'))
    {
        if line.starts_with('[') {
            let normalized = if line == "[Device]" {
                "[Interface]"
            } else {
                line
            };
            if !matches!(normalized, "[Interface]" | "[Peer]")
                || !seen_sections.insert(normalized.to_owned())
            {
                return Err(SubscriptionError::Invalid);
            }
            section = normalized;
            ini.push_str(normalized);
            ini.push('\n');
            continue;
        }
        let (key, value) = line.split_once('=').ok_or(SubscriptionError::Invalid)?;
        let key = key.trim();
        let value = value.split('#').next().unwrap_or("").trim();
        let allowed = if section == "[Interface]" {
            INTERFACE
        } else if section == "[Peer]" {
            PEER
        } else {
            return Err(SubscriptionError::Invalid);
        };
        if !allowed.split_whitespace().any(|k| k == key)
            || value.is_empty()
            || value.len() > 2048
            || fields.insert(key.to_owned(), value.to_owned()).is_some()
        {
            return Err(SubscriptionError::Invalid);
        }
        if matches!(
            key,
            "PrivateKey" | "PublicKey" | "PresharedKey" | "HeaderProtectionKey"
        ) && STANDARD.decode(value).map_or(true, |b| b.len() != 32)
        {
            return Err(SubscriptionError::Invalid);
        }
        if matches!(key, "Address" | "AllowedIPs") {
            for cidr in value.split(',') {
                let (ip, prefix) = cidr
                    .trim()
                    .split_once('/')
                    .ok_or(SubscriptionError::Invalid)?;
                let ip: std::net::IpAddr = ip.parse().map_err(|_| SubscriptionError::Invalid)?;
                let prefix: u8 = prefix.parse().map_err(|_| SubscriptionError::Invalid)?;
                if prefix > if ip.is_ipv4() { 32 } else { 128 } {
                    return Err(SubscriptionError::Invalid);
                }
            }
        }
        if key == "DNS"
            && value
                .split(',')
                .any(|ip| ip.trim().parse::<std::net::IpAddr>().is_err())
        {
            return Err(SubscriptionError::Invalid);
        }
        ini.push_str(key);
        ini.push_str(" = ");
        ini.push_str(value);
        ini.push('\n');
    }
    for required in [
        "PrivateKey",
        "Address",
        "DNS",
        "PublicKey",
        "AllowedIPs",
        "Endpoint",
    ] {
        if !fields.contains_key(required) {
            return Err(SubscriptionError::Invalid);
        }
    }
    let endpoint = Url::parse(&format!("udp://{}", fields["Endpoint"]))
        .map_err(|_| SubscriptionError::Invalid)?;
    if !endpoint.username().is_empty()
        || endpoint.password().is_some()
        || !matches!(endpoint.path(), "" | "/")
        || endpoint.query().is_some()
        || endpoint.fragment().is_some()
    {
        return Err(SubscriptionError::Invalid);
    }
    let host = endpoint
        .host_str()
        .ok_or(SubscriptionError::Invalid)?
        .trim_matches(['[', ']'])
        .to_owned();
    let port = endpoint
        .port()
        .filter(|p| *p > 0)
        .ok_or(SubscriptionError::Invalid)?;
    Ok(AwgProfile {
        name: name.chars().filter(|c| !c.is_control()).take(160).collect(),
        host,
        port,
        ini,
    })
}
