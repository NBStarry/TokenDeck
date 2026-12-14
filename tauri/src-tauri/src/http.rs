use std::sync::OnceLock;
#[cfg(not(mobile))]
use std::sync::RwLock;
use std::time::Duration;

// 响应体大小上限(4 MiB),防止异常/恶意大响应导致内存飙升或 OOM。
const MAX_RESPONSE_BYTES: usize = 4 * 1024 * 1024;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(12);

// 直连共享 Client(用于 relay 等私网/局域网请求):忽略代理且禁止自动重定向,防止泄露 Authorization。
static DIRECT_CLIENT: OnceLock<Result<reqwest::Client, String>> = OnceLock::new();

fn direct_client() -> Result<reqwest::Client, String> {
    DIRECT_CLIENT
        .get_or_init(|| {
            reqwest::Client::builder()
                .timeout(REQUEST_TIMEOUT)
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .build()
                .map_err(|e| format!("客户端初始化失败:{e}"))
        })
        .clone()
}

// 运行期可配置的 HTTP 代理(来自 config.proxyUrl)。代理变更时懒重建共享 Client,复用连接池。
#[cfg(not(mobile))]
static PROXY: RwLock<Option<String>> = RwLock::new(None);
#[cfg(not(mobile))]
static PROXIED_CLIENT: RwLock<Option<(Option<String>, reqwest::Client)>> = RwLock::new(None);

#[cfg(not(mobile))]
pub fn set_proxy(url: Option<String>) {
    let cleaned = url.and_then(|s| {
        let t = s.trim().to_string();
        if t.is_empty() { None } else { Some(t) }
    });
    if let Ok(mut g) = PROXY.write() {
        *g = cleaned;
    }
    if let Ok(mut c) = PROXIED_CLIENT.write() {
        *c = None;
    }
}

#[cfg(not(mobile))]
fn proxied_client() -> Result<reqwest::Client, String> {
    let desired = PROXY.read().ok().and_then(|g| g.clone());
    if let Ok(guard) = PROXIED_CLIENT.read() {
        if let Some((ref cached_proxy, ref client)) = *guard {
            if *cached_proxy == desired {
                return Ok(client.clone());
            }
        }
    }
    let mut builder = reqwest::Client::builder().timeout(REQUEST_TIMEOUT);
    // 配了代理就让 reqwest 走它(all=http+https,经代理 CONNECT 隧道)。
    // 代理串非法时忽略(直连),不阻断取数。
    if let Some(ref p) = desired {
        if let Ok(proxy) = reqwest::Proxy::all(p) {
            builder = builder.proxy(proxy);
        }
    }
    let client = builder
        .build()
        .map_err(|e| format!("客户端初始化失败:{e}"))?;
    if let Ok(mut guard) = PROXIED_CLIENT.write() {
        *guard = Some((desired, client.clone()));
    }
    Ok(client)
}

async fn read_bounded_bytes(
    mut resp: reqwest::Response,
    max_bytes: usize,
) -> Result<Vec<u8>, String> {
    if let Some(len) = resp.content_length() {
        if len > max_bytes as u64 {
            return Err("接口返回体过大".to_string());
        }
    }
    let mut buf = Vec::new();
    while let Some(chunk) = resp.chunk().await.map_err(|e| format!("网络错误:{e}"))? {
        if buf.len().saturating_add(chunk.len()) > max_bytes {
            return Err("接口返回体过大".to_string());
        }
        buf.extend_from_slice(&chunk);
    }
    Ok(buf)
}

async fn execute_json(
    client: reqwest::Client,
    url: &str,
    headers: &[(&str, &str)],
    max_bytes: usize,
) -> Result<(serde_json::Value, u16), String> {
    let mut req = client.get(url);
    for (k, v) in headers {
        req = req.header(*k, *v);
    }
    let resp = req.send().await.map_err(|e| format!("网络错误:{e}"))?;
    let status = resp.status().as_u16();
    let bytes = read_bounded_bytes(resp, max_bytes).await?;
    match serde_json::from_slice::<serde_json::Value>(&bytes) {
        Ok(value) => Ok((value, status)),
        // 非 2xx(如 401 空响应或 502 HTML)保留真实 HTTP 状态码,避免吞掉 401 错误。
        Err(_) if !(200..300).contains(&status) => Ok((serde_json::Value::Null, status)),
        Err(_) => Err("接口返回无法解析".to_string()),
    }
}

#[cfg(not(mobile))]
pub async fn get_json(url: &str, headers: &[(&str, &str)]) -> Result<(serde_json::Value, u16), String> {
    let client = proxied_client()?;
    execute_json(client, url, headers, MAX_RESPONSE_BYTES).await
}

// 直连(忽略全局代理)版 get_json。用于 relay 等私网/局域网(Tailscale)请求——不该走 GFW 代理。
pub async fn get_json_direct(url: &str, headers: &[(&str, &str)]) -> Result<(serde_json::Value, u16), String> {
    let client = direct_client()?;
    execute_json(client, url, headers, MAX_RESPONSE_BYTES).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;
    use wiremock::{Mock, MockServer, ResponseTemplate};
    use wiremock::matchers::{method, path, header};

    #[tokio::test]
    #[serial]
    async fn returns_json_and_status() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/u")).and(header("x-test", "1"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
            .mount(&server).await;
        let url = format!("{}/u", server.uri());
        let (v, status) = get_json(&url, &[("x-test", "1")]).await.unwrap();
        assert_eq!(status, 200);
        assert_eq!(v["ok"], serde_json::json!(true));
    }

    #[tokio::test]
    #[serial]
    async fn surfaces_non_2xx_status_even_without_json_body() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/u"))
            .respond_with(ResponseTemplate::new(401).set_body_string("Unauthorized"))
            .mount(&server).await;
        let url = format!("{}/u", server.uri());
        let (_v, status) = get_json(&url, &[]).await.unwrap();
        assert_eq!(status, 401);
        let (_v2, status2) = get_json_direct(&url, &[]).await.unwrap();
        assert_eq!(status2, 401);
    }

    #[tokio::test]
    #[serial]
    async fn get_json_direct_ignores_proxy() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/u"))
            .respond_with(ResponseTemplate::new(200).set_body_json(serde_json::json!({"ok":true})))
            .mount(&server).await;
        // 设一个指向黑洞的代理:若 get_json_direct 误走代理会连不上
        set_proxy(Some("http://127.0.0.1:9".to_string()));
        let (v, status) = get_json_direct(&format!("{}/u", server.uri()), &[]).await.unwrap();
        assert_eq!(status, 200);
        assert_eq!(v["ok"], serde_json::json!(true));
        set_proxy(None);
    }

    #[tokio::test]
    #[serial]
    async fn get_json_direct_does_not_follow_redirects() {
        let server = MockServer::start().await;
        Mock::given(method("GET")).and(path("/usage"))
            .respond_with(ResponseTemplate::new(302).insert_header("Location", "http://127.0.0.1:9/leak"))
            .mount(&server).await;
        let (_v, status) = get_json_direct(
            &format!("{}/usage", server.uri()),
            &[("Authorization", "Bearer secret-token")],
        )
        .await
        .unwrap();
        assert_eq!(status, 302);
    }

    #[tokio::test]
    #[serial]
    async fn rejects_oversized_response_body() {
        let server = MockServer::start().await;
        let payload = format!(r#"{{"pad":"{}"}}"#, "a".repeat(2048));
        Mock::given(method("GET")).and(path("/big"))
            .respond_with(ResponseTemplate::new(200).set_body_string(payload))
            .mount(&server).await;
        let client = direct_client().unwrap();
        let err = execute_json(client, &format!("{}/big", server.uri()), &[], 512)
            .await
            .unwrap_err();
        assert!(err.contains("过大"));
    }
}
