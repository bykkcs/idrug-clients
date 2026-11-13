/// Deployed profile DTO exposes the canonical account key as telegram_id.
/// Older payloads used id; a database row id must not override the canonical key.
pub fn identity(raw: &Value) -> Option<String> {
    let v = raw
        .pointer("/user/telegram_id")
        .filter(|v| !v.is_null())
        .or_else(|| raw.pointer("/user/id"))?;
    v.as_str()
        .filter(|s| !s.is_empty() && s.len() <= 256 && !s.chars().any(char::is_control))
        .map(str::to_owned)
        .or_else(|| v.as_u64().map(|n| n.to_string()))
}
use serde_json::{json, Map, Value};
fn text(v: &Value, n: usize) -> Value {
    v.as_str()
        .map(|s| {
            json!(s
                .chars()
                .filter(|c| !c.is_control())
                .take(n)
                .collect::<String>())
        })
        .unwrap_or(Value::Null)
}
fn scalar(v: &Value) -> Value {
    if v.is_number() || v.is_boolean() {
        v.clone()
    } else {
        text(v, 256)
    }
}
pub fn public_profile(raw: &Value) -> Value {
    let mut user = Map::new();
    for key in ["id", "email", "username", "first_name"] {
        user.insert(key.into(), scalar(&raw["user"][key]));
    }
    user.insert(
        "id".into(),
        identity(raw).map(Value::String).unwrap_or(Value::Null),
    );
    user.insert(
        "photo_url".into(),
        text(
            raw["user"]
                .get("photo_url")
                .or_else(|| raw["user"].get("picture"))
                .or_else(|| raw["user"].get("avatarUrl"))
                .unwrap_or(&Value::Null),
            4096,
        ),
    );
    let mut sub = Map::new();
    for key in [
        "status",
        "plan",
        "tariff",
        "days_left",
        "expires_in_days",
        "expires_at",
        "end_date",
        "traffic_used",
        "traffic_limit",
        "routes_count",
    ] {
        sub.insert(key.into(), scalar(&raw["subscription"][key]));
    }
    let mut prices = Map::new();
    if let Some(values) = raw["prices"].as_object() {
        for (k, v) in values {
            let Ok(n) = k.parse::<u32>() else {
                continue;
            };
            if n == 0 {
                continue;
            }
            let p = v
                .as_u64()
                .or_else(|| v.as_f64().map(|f| f as u64))
                .or_else(|| v.as_str().and_then(|s| s.parse().ok()));
            if let Some(p) = p {
                prices.insert(n.to_string(), json!(p));
            }
        }
    }
    let mut durations = Map::new();
    if let Some(values) = raw["durations"].as_object() {
        for (k, v) in values {
            if k.parse::<u32>().is_ok() {
                durations.insert(k.clone(), text(v, 80));
            }
        }
    }
    json!({"user":user,"subscription":sub,"prices":prices,"durations":durations,"telegram":if raw["telegram"].is_object(){json!({
        "linked":raw["telegram"]["linked"].as_bool().unwrap_or(false),"bot_username":text(&raw["telegram"]["bot_username"],80),"bot_url":text(&raw["telegram"]["bot_url"],2048)})}else{Value::Null}})
}
