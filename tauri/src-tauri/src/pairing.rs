use crate::models::{AppConfig, RelayConfig};
use crate::state::{RelayPayload, AppState};
use serde::Deserialize;
use std::net::IpAddr;

#[derive(Deserialize)]
struct PairingCode {
    #[serde(default)]
    version: Option<u32>,
    #[serde(default)]
    kind: Option<String>,
    url: String,
    secret: String,
}

fn allows_plain_http(host: &str) -> bool {
    // URL 序列化的 IPv6 字面量保留方括号；域名不做 DNS 解析。
    match host.trim_matches(['[', ']']).parse::<IpAddr>() {
        Ok(IpAddr::V4(ip)) => {
            ip.is_loopback() || ip.is_private() || ip.is_link_local()
                || matches!(ip.octets(), [100, 64..=127, _, _])
        }
        Ok(IpAddr::V6(ip)) => ip.is_loopback() || ip.is_unique_local() || ip.is_unicast_link_local(),
        Err(_) => host == "localhost",
    }
}

pub fn validate_relay(url: &str, secret: &str) -> Result<RelayConfig, String> {
    let mut parsed = reqwest::Url::parse(url.trim()).map_err(|_| "中转地址无效")?;
    if !matches!(parsed.scheme(), "http" | "https") || parsed.host_str().is_none()
        || !parsed.username().is_empty() || parsed.password().is_some()
        || parsed.query().is_some() || parsed.fragment().is_some() || parsed.path() != "/"
    {
        return Err("二维码中的中转地址无效，请在 Mac 重新生成".into());
    }
    if parsed.scheme() == "http" && !parsed.host_str().is_some_and(allows_plain_http) {
        return Err("仅本机、局域网或 Tailscale IP 可使用 HTTP，其他地址请使用 HTTPS".into());
    }
    let secret = secret.trim();
    if secret.is_empty() || secret.len() > 512 || secret.chars().any(|c| c.is_control()) {
        return Err("中转密钥无效，请在 Mac 重新生成二维码".into());
    }
    parsed.set_path("");
    Ok(RelayConfig { url: parsed.to_string().trim_end_matches('/').into(), secret: secret.into(), enabled: true })
}

pub fn parse_code(code: &str) -> Result<RelayConfig, String> {
    if code.len() > 4096 { return Err("不是有效的 TokenDeck 配对码".into()); }
    let code: PairingCode = serde_json::from_str(code).map_err(|_| "请扫描 Mac TokenDeck 中的配对二维码")?;
    if code.version.is_some_and(|v| v != 1) || code.kind.as_deref().is_some_and(|k| k != "tokendeck-relay") {
        return Err("不支持此配对码，请更新 TokenDeck 后重试".into());
    }
    validate_relay(&code.url, &code.secret)
}

pub fn merged_config(current: &AppConfig, relay: RelayConfig, payload: &RelayPayload) -> AppConfig {
    let mut next = current.clone();
    next.relay = Some(relay);
    // 防空覆盖:当 payload.config 缺失/空 services 且 payload.services 也为空时,保留已有 services。
    let incoming_services = match payload.config.as_ref() {
        Some(c) if !c.services.is_empty() => Some(c.services.clone()),
        _ if !payload.services.is_empty() => {
            Some(payload.services.iter().map(|s| s.config.clone()).collect())
        }
        _ => None,
    };
    if let Some(mut services) = incoming_services {
        // Only display settings cross the relay boundary; no desktop credential paths.
        for service in &mut services {
            service.credential_file = None;
        }
        next.services = services;
    }
    if let Some(config) = &payload.config {
        next.refresh_seconds = config.refresh_seconds.clamp(60, 86400);
        next.alerts = config.alerts.clone();
    }
    next
}

pub async fn connect(state: &AppState, relay: RelayConfig) -> Result<RelayPayload, String> {
    let payload = crate::fetchers::fetch_relay(&relay).await
        .map_err(|e| format!("{e}。请确认 Mac TokenDeck 正在运行，且两台设备在同一局域网或已连接 Tailscale。原配置未更改。"))?;
    let mut config = state.config.lock().unwrap();
    let next = merged_config(&config, relay, &payload);
    crate::config_store::save(&next).map_err(|_| "无法保存配对配置，请重试")?;
    *config = next;
    Ok(payload)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;
    use wiremock::{Mock, MockServer, ResponseTemplate};
    use wiremock::matchers::{method, path, header};

    #[test]
    fn http_relay_requires_local_or_tailscale_host() {
        for host in [
            "localhost", "127.1.2.3", "[::1]", "10.1.2.3", "172.16.0.1", "172.31.255.255",
            "192.168.1.2", "169.254.0.1", "[fe80::1]", "[fc00::1]", "[fdff::1]",
            "100.64.0.0", "100.127.255.255",
        ] {
            assert!(validate_relay(&format!("http://{host}:8787"), "test").is_ok(), "{host}");
        }
        for host in [
            "8.8.8.8", "[2001:db8::1]", "172.15.255.255", "172.32.0.0", "100.63.255.255",
            "100.128.0.0", "example.org", "localhost.example.org", "192.168.0.1.example.org",
        ] {
            let error = validate_relay(&format!("http://{host}"), "test").unwrap_err();
            assert!(error.contains("HTTPS"), "{host}");
            assert!(validate_relay(&format!("https://{host}"), "test").is_ok(), "{host}");
        }
    }

    #[test]
    fn accepts_versioned_and_legacy_codes_without_leaking_invalid_input() {
        assert!(parse_code(r#"{"version":1,"kind":"tokendeck-relay","url":"http://192.168.1.2:8787","secret":"test"}"#).is_ok());
        assert!(parse_code(r#"{"url":"http://100.64.1.2:8787","secret":"test"}"#).is_ok());
        for code in ["not-a-code", r#"{"version":99,"url":"http://host","secret":"secret-value"}"#,
            r#"{"url":"file:///tmp/a","secret":"secret-value"}"#, r#"{"url":"http://user:pw@host","secret":"secret-value"}"#,
            r#"{"url":"http://host/?token=x","secret":"secret-value"}"#] {
            assert!(!parse_code(code).unwrap_err().contains("secret-value"));
        }
    }

    #[tokio::test]
    async fn saved_public_http_relay_is_rejected_before_fetch() {
        let relay = RelayConfig {
            url: "http://relay.example.invalid".into(),
            secret: "test".into(),
            enabled: true,
        };
        let error = crate::fetchers::fetch_relay(&relay).await.unwrap_err();
        assert!(error.contains("HTTPS"));
    }

    #[tokio::test]
    #[serial]
    async fn failed_pairing_preserves_previous_configuration() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/usage"))
            .respond_with(ResponseTemplate::new(401).set_body_json(serde_json::json!({}))).mount(&server).await;
        let original = AppConfig::default();
        let state = AppState::new(original.clone());
        assert!(connect(&state, validate_relay(&server.uri(), "invalid").unwrap()).await.is_err());
        assert_eq!(*state.config.lock().unwrap(), original);
    }

    #[tokio::test]
    #[serial]
    async fn successful_pairing_persists_settings_and_supports_restart() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/usage")).and(header("authorization", "Bearer test"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({
                "services": [], "config": {"refreshSeconds":120,"alerts":{"enabled":false},
                "services":[{"id":"custom","title":"My channel","credentialFile":"private.json","display":{"balance":false}}]}
            }))).mount(&server).await;
        let mut config = AppConfig::default();
        config.proxy_url = Some("http://127.0.0.1:7897".into());
        let state = AppState::new(config);
        connect(&state, validate_relay(&server.uri(), "test").unwrap()).await.unwrap();
        let saved = crate::config_store::load();
        assert_eq!(saved.proxy_url.as_deref(), Some("http://127.0.0.1:7897"));
        assert_eq!(saved.refresh_seconds, 120);
        assert!(!saved.alerts.enabled);
        assert_eq!(saved.services[0].id, "custom");
        assert!(!saved.services[0].display.balance);
        assert_eq!(saved.services[0].credential_file, None);
        assert_eq!(saved.relay.unwrap().secret, "test");
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    fn merged_config_refuses_to_wipe_services_on_empty_payload() {
        let current = AppConfig::default();
        let relay = RelayConfig {
            url: "http://100.64.0.1:8787".into(),
            secret: "sec".into(),
            enabled: true,
        };
        let empty_payload = RelayPayload {
            ts: None,
            services: vec![],
            config: None,
            routing: None,
        };
        let next = merged_config(&current, relay, &empty_payload);
        assert_eq!(next.services.len(), current.services.len());
        assert_eq!(next.services[0].id, current.services[0].id);
    }
}
