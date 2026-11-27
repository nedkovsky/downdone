use super::error::RcloneStatsSnapshot;
use base64::{engine::general_purpose::STANDARD, Engine};
use std::{collections::HashMap, io, time::Duration};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use uuid::Uuid;
#[derive(Debug, Clone)]
pub struct RcloneRCEndpoint {
    pub port: u16,
    pub username: String,
    pub password: String,
}
impl RcloneRCEndpoint {
    pub fn allocate() -> Result<Self, io::Error> {
        let listener = std::net::TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        Ok(Self {
            port,
            username: format!("yd-{}", Uuid::new_v4()),
            password: format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple()),
        })
    }
    pub fn addr(&self) -> String {
        format!("127.0.0.1:{}", self.port)
    }
    pub fn env_vars(&self) -> HashMap<String, String> {
        HashMap::from([
            ("RCLONE_RC_USER".into(), self.username.clone()),
            ("RCLONE_RC_PASS".into(), self.password.clone()),
        ])
    }
}
#[derive(Debug, Clone)]
pub struct RcloneRCClient {
    pub endpoint: RcloneRCEndpoint,
}
impl RcloneRCClient {
    pub fn new(endpoint: RcloneRCEndpoint) -> Self {
        Self { endpoint }
    }
    pub async fn fetch_stats(&self) -> Option<RcloneStatsSnapshot> {
        tokio::time::timeout(Duration::from_secs(5), self.fetch())
            .await
            .ok()
            .flatten()
    }
    async fn fetch(&self) -> Option<RcloneStatsSnapshot> {
        let mut stream = tokio::time::timeout(
            Duration::from_secs(2),
            tokio::net::TcpStream::connect(self.endpoint.addr()),
        )
        .await
        .ok()?
        .ok()?;
        let auth = STANDARD.encode(format!(
            "{}:{}",
            self.endpoint.username, self.endpoint.password
        ));
        let req = format!("POST /core/stats HTTP/1.1\r\nHost: {}\r\nAuthorization: Basic {auth}\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{{}}",self.endpoint.addr());
        tokio::time::timeout(Duration::from_secs(2), stream.write_all(req.as_bytes()))
            .await
            .ok()?
            .ok()?;
        let mut data = Vec::new();
        let mut buf = [0; 4096];
        loop {
            let n = tokio::time::timeout(Duration::from_secs(2), stream.read(&mut buf))
                .await
                .ok()?
                .ok()?;
            if n == 0 {
                break;
            }
            data.extend_from_slice(&buf[..n]);
            if data.len() > 4 * 1024 * 1024 {
                return None;
            }
            if let Some((head, body)) = split(&data) {
                let headers = std::str::from_utf8(head).ok()?;
                if let Some(len) = headers.lines().find_map(|l| {
                    let (k, v) = l.split_once(':')?;
                    k.eq_ignore_ascii_case("content-length")
                        .then(|| v.trim().parse::<usize>().ok())
                        .flatten()
                }) {
                    if body.len() >= len {
                        break;
                    }
                } else if headers.lines().any(|l| {
                    l.to_ascii_lowercase().starts_with("transfer-encoding:")
                        && l.to_ascii_lowercase().contains("chunked")
                }) && decode_chunked(body).is_some()
                {
                    break;
                }
            }
        }
        let (head, body) = split(&data)?;
        let headers = std::str::from_utf8(head).ok()?;
        if headers.lines().next()?.split_whitespace().nth(1)? != "200" {
            return None;
        }
        let body = if headers.lines().any(|l| {
            l.to_ascii_lowercase().starts_with("transfer-encoding:")
                && l.to_ascii_lowercase().contains("chunked")
        }) {
            decode_chunked(body)?
        } else if let Some(len) = headers.lines().find_map(|l| {
            let (k, v) = l.split_once(':')?;
            k.eq_ignore_ascii_case("content-length")
                .then(|| v.trim().parse::<usize>().ok())
                .flatten()
        }) {
            body.get(..len)?.to_vec()
        } else {
            body.to_vec()
        };
        let v = serde_json::from_slice(&body).ok()?;
        RcloneStatsSnapshot::from_json(&v)
    }
}
fn split(data: &[u8]) -> Option<(&[u8], &[u8])> {
    let i = data.windows(4).position(|w| w == b"\r\n\r\n")?;
    Some((&data[..i], &data[i + 4..]))
}
fn decode_chunked(mut data: &[u8]) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    loop {
        let i = data.windows(2).position(|w| w == b"\r\n")?;
        let size = usize::from_str_radix(
            std::str::from_utf8(&data[..i])
                .ok()?
                .split(';')
                .next()?
                .trim(),
            16,
        )
        .ok()?;
        data = &data[i + 2..];
        if size == 0 {
            return (data.len() >= 2).then_some(out);
        }
        let end = size.checked_add(2)?;
        if data.len() < end || &data[size..end] != b"\r\n" {
            return None;
        }
        out.extend_from_slice(&data[..size]);
        data = &data[end..];
    }
}
