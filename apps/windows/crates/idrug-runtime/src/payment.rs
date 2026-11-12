use crate::{
    api::{Api, ApiError},
    http::Method,
};
use serde::Serialize;
use serde_json::{json, Value};
use url::Url;

#[derive(Debug, Serialize)]
pub struct Promo {
    pub code: String,
    pub duration: u32,
    pub final_price_rub: u64,
    pub discount_rub: u64,
    pub bonus_days: u64,
}

// This is an actionable result for a trusted native opener, not a command line.
pub struct Payment {
    url: Url,
    pub payment_id: Option<String>,
    pub order_id: Option<String>,
}
impl Payment {
    pub fn trusted_url(&self) -> &Url {
        &self.url
    }
}

pub fn promo_code(value: &str) -> Result<String, ApiError> {
    let value = value.trim().to_uppercase();
    let count = value.chars().count();
    if value.is_empty() {
        return Ok(value);
    }
    if !(3..=64).contains(&count)
        || !value.chars().enumerate().all(|(i, c)| {
            c.is_ascii_uppercase()
                || c.is_ascii_digit()
                || ('А'..='Я').contains(&c)
                || c == 'Ё'
                || (i > 0 && matches!(c, '_' | '-'))
        })
    {
        return Err(ApiError::InvalidInput);
    }
    Ok(value)
}

fn valid_duration(duration: u32, profile: &Value) -> Result<(), ApiError> {
    if duration == 0
        || profile
            .get("prices")
            .and_then(|p| p.get(duration.to_string()))
            .is_none()
    {
        return Err(ApiError::InvalidInput);
    }
    Ok(())
}

pub fn trusted_payment_url(value: &str) -> Result<Url, ApiError> {
    let url = Url::parse(value).map_err(|_| ApiError::InvalidResponse)?;
    let host = url.host_str().unwrap_or("");
    if url.scheme() != "https"
        || !url.username().is_empty()
        || url.password().is_some()
        || url.port().is_some_and(|p| p != 443)
        || !(host == "mulenpay.com" || host.ends_with(".mulenpay.com"))
    {
        return Err(ApiError::InvalidResponse);
    }
    Ok(url)
}

impl Api {
    pub async fn validate_promo(
        &self,
        duration: u32,
        code: &str,
        profile: &Value,
    ) -> Result<Promo, ApiError> {
        valid_duration(duration, profile)?;
        let code = promo_code(code)?;
        if code.is_empty() {
            return Err(ApiError::InvalidInput);
        }
        let value = self
            .json(
                "/api/promos/validate",
                Method::Post,
                Some(json!({"duration":duration,"code":code})),
            )
            .await?;
        let p = value.get("promo").ok_or(ApiError::InvalidResponse)?;
        let final_price_rub = p["final_price_rub"]
            .as_u64()
            .filter(|n| *n > 0)
            .ok_or(ApiError::InvalidResponse)?;
        let discount_rub = p["discount_rub"]
            .as_u64()
            .ok_or(ApiError::InvalidResponse)?;
        let bonus_days = p["bonus_days"].as_u64().ok_or(ApiError::InvalidResponse)?;
        if p["code"].as_str() != Some(code.as_str()) {
            return Err(ApiError::InvalidResponse);
        }
        Ok(Promo {
            code,
            duration,
            final_price_rub,
            discount_rub,
            bonus_days,
        })
    }
    pub async fn create_payment(
        &self,
        duration: u32,
        code: &str,
        profile: &Value,
    ) -> Result<Payment, ApiError> {
        valid_duration(duration, profile)?;
        let code = promo_code(code)?;
        let form_bytes = {
            let mut form = url::form_urlencoded::Serializer::new(String::new());
            form.append_pair("location", "vless_bundle")
                .append_pair("duration", &duration.to_string())
                .append_pair("source", "windows");
            if !code.is_empty() {
                form.append_pair("promo_code", &code);
            }
            form.finish().into_bytes()
        };
        let result = self
            .call(
                "/api/pay",
                Method::Post,
                Some(form_bytes),
                "application/x-www-form-urlencoded;charset=UTF-8",
            )
            .await?;
        let url = trusted_payment_url(
            result
                .get("payment_url")
                .or_else(|| result.get("paymentUrl"))
                .and_then(Value::as_str)
                .unwrap_or(""),
        )?;
        Ok(Payment {
            url,
            payment_id: result
                .get("payment_id")
                .and_then(Value::as_str)
                .map(str::to_owned),
            order_id: result
                .get("uuid")
                .and_then(Value::as_str)
                .map(str::to_owned),
        })
    }
}
