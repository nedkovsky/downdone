use crate::http::policy::{resolve_and_validate_host_with_policy, HttpError};
use base64::Engine;
use rand_core::{OsRng, RngCore};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use url::Url;

const MAX_HEADER_BYTES: usize = 64 * 1024;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(15);
const UPSTREAM_CONNECT_TIMEOUT: Duration = Duration::from_secs(20);

/// Loopback HTTP/HTTPS proxy with public-address filtering and DNS IP pinning.
pub struct SafeHttpProxy {
    addr: SocketAddr,
    token: String,
    shutdown_tx: watch::Sender<bool>,
    accept_task: Option<JoinHandle<()>>,
}

impl SafeHttpProxy {
    /// Starts the safe proxy on `127.0.0.1:0` with strict SSRF protection enabled.
    pub async fn start() -> Result<Self, HttpError> {
        Self::start_with_policy(false).await
    }

    /// Starts the authenticated engine proxy with a private-IP override for tests.
    pub async fn start_with_policy(allow_private: bool) -> Result<Self, HttpError> {
        Self::bind(allow_private, true).await
    }

    /// Browser command-line proxy settings do not support supplying credentials.
    /// Use an ephemeral browser-owned listener on loopback with public egress only.
    pub async fn start_for_browser() -> Result<Self, HttpError> {
        Self::bind(false, false).await
    }

    async fn bind(allow_private: bool, require_auth: bool) -> Result<Self, HttpError> {
        let listener = TcpListener::bind("127.0.0.1:0")
            .await
            .map_err(|e| HttpError::Proxy(format!("failed to bind loopback proxy: {e}")))?;
        let addr = listener
            .local_addr()
            .map_err(|e| HttpError::Proxy(format!("failed to inspect proxy address: {e}")))?;

        let token = generate_hex_token(32);
        let expected_auth = require_auth.then(|| {
            Arc::new(format!(
                "Basic {}",
                base64::engine::general_purpose::STANDARD.encode(format!("dd:{token}"))
            ))
        });
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);

        let accept_task = tokio::spawn(async move {
            loop {
                tokio::select! {
                    biased;
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    accepted = listener.accept() => {
                        let Ok((stream, _peer)) = accepted else {
                            break;
                        };
                        let auth = expected_auth.clone();
                        let mut conn_shutdown = shutdown_rx.clone();
                        tokio::spawn(async move {
                            tokio::select! {
                                _ = handle_client(stream, auth, allow_private) => {}
                                _ = async move {
                                    while !*conn_shutdown.borrow() {
                                        if conn_shutdown.changed().await.is_err() {
                                            break;
                                        }
                                    }
                                } => {}
                            }
                        });
                    }
                }
            }
        });

        Ok(Self {
            addr,
            token,
            shutdown_tx,
            accept_task: Some(accept_task),
        })
    }

    pub fn proxy_url(&self) -> String {
        format!("http://dd:{}@127.0.0.1:{}", self.token, self.addr.port())
    }

    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn authorization_header(&self) -> String {
        format!(
            "Basic {}",
            base64::engine::general_purpose::STANDARD.encode(format!("dd:{}", self.token))
        )
    }

    pub fn shutdown(&mut self) {
        let _ = self.shutdown_tx.send(true);
        if let Some(task) = self.accept_task.take() {
            task.abort();
        }
    }
}

impl Drop for SafeHttpProxy {
    fn drop(&mut self) {
        self.shutdown();
    }
}

pub(crate) fn generate_hex_token(num_bytes: usize) -> String {
    let mut bytes = vec![0u8; num_bytes];
    OsRng.fill_bytes(&mut bytes);
    let mut hex = String::with_capacity(num_bytes * 2);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

struct ParsedProxyRequest {
    method: String,
    target: String,
    headers: Vec<(String, String)>,
    leftover: Vec<u8>,
}

impl ParsedProxyRequest {
    fn header_value(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

async fn read_proxy_request(stream: &mut TcpStream) -> Result<ParsedProxyRequest, ()> {
    let mut buf = Vec::with_capacity(2048);
    let mut chunk = [0u8; 4096];

    let header_end = loop {
        let n = tokio::time::timeout(HEADER_READ_TIMEOUT, stream.read(&mut chunk))
            .await
            .map_err(|_| ())?
            .map_err(|_| ())?;
        if n == 0 {
            return Err(());
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() > MAX_HEADER_BYTES {
            return Err(());
        }
    };

    let header_bytes = &buf[..header_end];
    let leftover = buf[header_end + 4..].to_vec();
    let header_text = std::str::from_utf8(header_bytes).map_err(|_| ())?;
    let mut lines = header_text.split("\r\n");
    let request_line = lines.next().ok_or(())?;
    let mut parts = request_line.split_whitespace();
    let method = parts.next().ok_or(())?.to_ascii_uppercase();
    let target = parts.next().ok_or(())?.to_string();
    let version = parts.next().ok_or(())?;
    if !version.starts_with("HTTP/") || parts.next().is_some() {
        return Err(());
    }

    let mut headers = Vec::new();
    for line in lines {
        if line.is_empty() {
            continue;
        }
        let Some((name, value)) = line.split_once(':') else {
            return Err(());
        };
        headers.push((name.trim().to_string(), value.trim().to_string()));
    }

    Ok(ParsedProxyRequest {
        method,
        target,
        headers,
        leftover,
    })
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

async fn write_error_response(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    extra_headers: &[(&str, &str)],
) {
    let mut resp = format!("HTTP/1.1 {status} {reason}\r\n");
    for (k, v) in extra_headers {
        resp.push_str(&format!("{k}: {v}\r\n"));
    }
    resp.push_str("Content-Length: 0\r\nConnection: close\r\n\r\n");
    let _ = stream.write_all(resp.as_bytes()).await;
    let _ = stream.shutdown().await;
}

async fn handle_client(
    mut client: TcpStream,
    expected_auth: Option<Arc<String>>,
    allow_private: bool,
) {
    let Ok(req) = read_proxy_request(&mut client).await else {
        write_error_response(&mut client, 400, "Bad Request", &[]).await;
        return;
    };

    let authorized = expected_auth.is_none_or(|expected| {
        req.header_value("proxy-authorization")
            .is_some_and(|value| constant_time_eq(value.as_bytes(), expected.as_bytes()))
    });

    if !authorized {
        write_error_response(
            &mut client,
            407,
            "Proxy Authentication Required",
            &[("Proxy-Authenticate", "Basic realm=\"DownDone\"")],
        )
        .await;
        return;
    }

    if req.method == "CONNECT" {
        handle_connect(&mut client, &req, allow_private).await;
    } else {
        handle_plain_http(&mut client, &req, allow_private).await;
    }
}

fn parse_connect_target(target: &str) -> Option<(String, u16)> {
    if let Some(rest) = target.strip_prefix('[') {
        let (host, after) = rest.split_once(']')?;
        if host.is_empty() {
            return None;
        }
        let port = if after.is_empty() {
            443
        } else {
            after.strip_prefix(':')?.parse::<u16>().ok()?
        };
        if port == 0 {
            return None;
        }
        Some((host.to_string(), port))
    } else {
        let (host, port) = match target.rsplit_once(':') {
            Some((h, p)) => (h, p.parse::<u16>().ok()?),
            None => (target, 443),
        };
        if host.is_empty() || port == 0 {
            return None;
        }
        Some((host.to_string(), port))
    }
}

async fn connect_verified(addrs: &[SocketAddr]) -> Result<TcpStream, std::io::Error> {
    let mut last_err = std::io::Error::new(
        std::io::ErrorKind::AddrNotAvailable,
        "no verified addresses",
    );
    for &addr in addrs {
        match tokio::time::timeout(UPSTREAM_CONNECT_TIMEOUT, TcpStream::connect(addr)).await {
            Ok(Ok(stream)) => return Ok(stream),
            Ok(Err(err)) => last_err = err,
            Err(_) => {
                last_err = std::io::Error::new(std::io::ErrorKind::TimedOut, "upstream timeout");
            }
        }
    }
    Err(last_err)
}

async fn handle_connect(client: &mut TcpStream, req: &ParsedProxyRequest, allow_private: bool) {
    let Some((host, port)) = parse_connect_target(&req.target) else {
        write_error_response(client, 400, "Bad Request", &[]).await;
        return;
    };

    let addrs = match resolve_and_validate_host_with_policy(&host, port, allow_private).await {
        Ok(addrs) => addrs,
        Err(HttpError::ForbiddenHost(_)) | Err(HttpError::BlockedAddress(_)) => {
            write_error_response(client, 403, "Forbidden", &[]).await;
            return;
        }
        Err(HttpError::InvalidPort(_)) | Err(HttpError::InvalidUrl(_)) => {
            write_error_response(client, 400, "Bad Request", &[]).await;
            return;
        }
        Err(_) => {
            write_error_response(client, 502, "Bad Gateway", &[]).await;
            return;
        }
    };

    let Ok(mut upstream) = connect_verified(&addrs).await else {
        write_error_response(client, 502, "Bad Gateway", &[]).await;
        return;
    };

    if client
        .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
        .await
        .is_err()
    {
        return;
    }

    if !req.leftover.is_empty() && upstream.write_all(&req.leftover).await.is_err() {
        return;
    }

    let _ = tokio::io::copy_bidirectional(client, &mut upstream).await;
}

async fn handle_plain_http(client: &mut TcpStream, req: &ParsedProxyRequest, allow_private: bool) {
    let Ok(url) = Url::parse(&req.target) else {
        write_error_response(client, 400, "Bad Request", &[]).await;
        return;
    };
    if url.scheme() != "http" || !url.username().is_empty() || url.password().is_some() {
        write_error_response(client, 400, "Bad Request", &[]).await;
        return;
    }
    let Some(host) = url.host_str() else {
        write_error_response(client, 400, "Bad Request", &[]).await;
        return;
    };
    let port = match url.port() {
        Some(0) => {
            write_error_response(client, 400, "Bad Request", &[]).await;
            return;
        }
        Some(p) => p,
        None => 80,
    };

    let addrs = match resolve_and_validate_host_with_policy(host, port, allow_private).await {
        Ok(addrs) => addrs,
        Err(HttpError::ForbiddenHost(_)) | Err(HttpError::BlockedAddress(_)) => {
            write_error_response(client, 403, "Forbidden", &[]).await;
            return;
        }
        Err(HttpError::InvalidPort(_)) | Err(HttpError::InvalidUrl(_)) => {
            write_error_response(client, 400, "Bad Request", &[]).await;
            return;
        }
        Err(_) => {
            write_error_response(client, 502, "Bad Gateway", &[]).await;
            return;
        }
    };

    let Ok(mut upstream) = connect_verified(&addrs).await else {
        write_error_response(client, 502, "Bad Gateway", &[]).await;
        return;
    };

    let mut path_and_query = url.path().to_string();
    if path_and_query.is_empty() {
        path_and_query.push('/');
    }
    if let Some(q) = url.query() {
        path_and_query.push('?');
        path_and_query.push_str(q);
    }

    let mut out = format!("{} {} HTTP/1.1\r\n", req.method, path_and_query);
    let mut has_host = false;
    for (k, v) in &req.headers {
        if k.eq_ignore_ascii_case("proxy-authorization")
            || k.eq_ignore_ascii_case("proxy-connection")
            || k.eq_ignore_ascii_case("connection")
        {
            continue;
        }
        if k.eq_ignore_ascii_case("host") {
            has_host = true;
        }
        out.push_str(&format!("{k}: {v}\r\n"));
    }
    if !has_host {
        if let Some(explicit_port) = url.port() {
            out.push_str(&format!("Host: {host}:{explicit_port}\r\n"));
        } else {
            out.push_str(&format!("Host: {host}\r\n"));
        }
    }
    out.push_str("Connection: close\r\n\r\n");

    if upstream.write_all(out.as_bytes()).await.is_err() {
        return;
    }
    if !req.leftover.is_empty() && upstream.write_all(&req.leftover).await.is_err() {
        return;
    }

    let _ = tokio::io::copy_bidirectional(client, &mut upstream).await;
}
