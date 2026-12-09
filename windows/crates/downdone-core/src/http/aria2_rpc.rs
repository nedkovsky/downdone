use crate::http::policy::HttpError;
use crate::http::safe_proxy::generate_hex_token;
use reqwest::redirect::Policy;
use reqwest::Client;
use serde_json::{json, Value};
use std::net::TcpListener;
use std::path::Path;
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::process::{Child, Command};
use uuid::Uuid;

#[derive(Debug, Clone, PartialEq)]
pub struct Aria2Status {
    pub gid: String,
    pub status: String,
    pub total_length: Option<u64>,
    pub completed_length: u64,
    pub download_speed: Option<f64>,
    pub connections: Option<u32>,
    pub error_code: Option<i32>,
    pub error_message: Option<String>,
}

impl Aria2Status {
    pub fn is_complete(&self) -> bool {
        self.status == "complete"
    }

    pub fn is_paused(&self) -> bool {
        self.status == "paused"
    }

    pub fn is_removed(&self) -> bool {
        self.status == "removed"
    }

    pub fn is_error(&self) -> bool {
        self.status == "error" || self.error_code.is_some_and(|c| c != 0)
    }

    fn from_value(gid_fallback: &str, value: &Value) -> Result<Self, HttpError> {
        let obj = value
            .as_object()
            .ok_or_else(|| HttpError::Rpc("tellStatus result is not an object".into()))?;

        let gid = parse_str(obj.get("gid")).unwrap_or_else(|| gid_fallback.to_string());
        let status = parse_str(obj.get("status")).unwrap_or_else(|| "unknown".to_string());
        let total_length = parse_u64(obj.get("totalLength")).filter(|&v| v > 0);
        let completed_length = parse_u64(obj.get("completedLength")).unwrap_or(0);
        let download_speed = parse_f64(obj.get("downloadSpeed")).filter(|&v| v > 0.0);
        let connections = parse_u64(obj.get("connections")).and_then(|v| u32::try_from(v).ok());
        let error_code = parse_i64(obj.get("errorCode")).and_then(|v| i32::try_from(v).ok());
        let error_message = parse_str(obj.get("errorMessage")).filter(|s| !s.is_empty());

        Ok(Self {
            gid,
            status,
            total_length,
            completed_length,
            download_speed,
            connections,
            error_code,
            error_message,
        })
    }
}

fn parse_str(v: Option<&Value>) -> Option<String> {
    match v? {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

fn parse_u64(v: Option<&Value>) -> Option<u64> {
    match v? {
        Value::String(s) => s.parse::<u64>().ok(),
        Value::Number(n) => n.as_u64(),
        _ => None,
    }
}

fn parse_i64(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::String(s) => s.parse::<i64>().ok(),
        Value::Number(n) => n.as_i64(),
        _ => None,
    }
}

fn parse_f64(v: Option<&Value>) -> Option<f64> {
    match v? {
        Value::String(s) => s.parse::<f64>().ok(),
        Value::Number(n) => n.as_f64(),
        _ => None,
    }
}

/// JSON-RPC 2.0 client for a local loopback `aria2c` daemon (`127.0.0.1`).
#[derive(Clone)]
pub struct Aria2RpcClient {
    rpc_url: String,
    port: u16,
    secret: String,
    client: Client,
}

impl Aria2RpcClient {
    pub fn connect(port: u16, secret: String) -> Result<Self, HttpError> {
        let client = Client::builder()
            .no_proxy()
            .redirect(Policy::none())
            .timeout(Duration::from_secs(10))
            .connect_timeout(Duration::from_secs(5))
            .build()
            .map_err(|e| HttpError::Rpc(format!("failed to create RPC HTTP client: {e}")))?;

        Ok(Self {
            rpc_url: format!("http://127.0.0.1:{port}/jsonrpc"),
            port,
            secret,
            client,
        })
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn rpc_url(&self) -> &str {
        &self.rpc_url
    }

    fn token_param(&self) -> Value {
        Value::String(format!("token:{}", self.secret))
    }

    async fn call(&self, method: &str, params: Vec<Value>) -> Result<Value, HttpError> {
        let payload = json!({
            "jsonrpc": "2.0",
            "id": Uuid::new_v4().to_string(),
            "method": method,
            "params": params,
        });

        let resp = self
            .client
            .post(&self.rpc_url)
            .json(&payload)
            .send()
            .await
            .map_err(|e| HttpError::Rpc(format!("RPC request {method} failed: {e}")))?;

        let status = resp.status();
        let body: Value = resp
            .json()
            .await
            .map_err(|e| HttpError::Rpc(format!("invalid RPC JSON for {method}: {e}")))?;

        if let Some(err) = body.get("error") {
            let msg = err
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("unknown aria2 RPC error");
            return Err(HttpError::Rpc(msg.to_string()));
        }

        if !status.is_success() {
            return Err(HttpError::Rpc(format!(
                "RPC {method} returned HTTP {}",
                status.as_u16()
            )));
        }

        body.get("result")
            .cloned()
            .ok_or_else(|| HttpError::Rpc(format!("RPC {method} missing result field")))
    }

    pub async fn wait_until_ready(&self, timeout: Duration) -> Result<String, HttpError> {
        let deadline = Instant::now() + timeout;
        let mut last_err = None;
        while Instant::now() < deadline {
            match self.get_version().await {
                Ok(version) => return Ok(version),
                Err(e) => {
                    last_err = Some(e);
                    tokio::time::sleep(Duration::from_millis(150)).await;
                }
            }
        }
        Err(last_err.unwrap_or_else(|| HttpError::Rpc("aria2 RPC readiness timed out".into())))
    }

    pub async fn get_version(&self) -> Result<String, HttpError> {
        let result = self
            .call("aria2.getVersion", vec![self.token_param()])
            .await?;
        result
            .get("version")
            .and_then(Value::as_str)
            .map(str::to_string)
            .ok_or_else(|| HttpError::Rpc("aria2.getVersion missing version".into()))
    }

    pub async fn add_uri(&self, uris: &[String], options: Value) -> Result<String, HttpError> {
        let result = self
            .call(
                "aria2.addUri",
                vec![self.token_param(), json!(uris), options],
            )
            .await?;
        result
            .as_str()
            .map(str::to_string)
            .ok_or_else(|| HttpError::Rpc("aria2.addUri did not return a GID".into()))
    }

    pub async fn tell_status(&self, gid: &str) -> Result<Aria2Status, HttpError> {
        let keys = json!([
            "gid",
            "status",
            "totalLength",
            "completedLength",
            "downloadSpeed",
            "connections",
            "errorCode",
            "errorMessage"
        ]);
        let result = self
            .call(
                "aria2.tellStatus",
                vec![self.token_param(), Value::String(gid.to_string()), keys],
            )
            .await?;
        Aria2Status::from_value(gid, &result)
    }

    pub async fn pause(&self, gid: &str) -> Result<String, HttpError> {
        let result = self
            .call(
                "aria2.pause",
                vec![self.token_param(), Value::String(gid.to_string())],
            )
            .await?;
        Ok(result.as_str().unwrap_or(gid).to_string())
    }

    pub async fn unpause(&self, gid: &str) -> Result<String, HttpError> {
        let result = self
            .call(
                "aria2.unpause",
                vec![self.token_param(), Value::String(gid.to_string())],
            )
            .await?;
        Ok(result.as_str().unwrap_or(gid).to_string())
    }

    pub async fn force_remove(&self, gid: &str) -> Result<String, HttpError> {
        let result = self
            .call(
                "aria2.forceRemove",
                vec![self.token_param(), Value::String(gid.to_string())],
            )
            .await?;
        Ok(result.as_str().unwrap_or(gid).to_string())
    }

    pub async fn shutdown(&self, force: bool) -> Result<(), HttpError> {
        let method = if force {
            "aria2.forceShutdown"
        } else {
            "aria2.shutdown"
        };
        let _ = self.call(method, vec![self.token_param()]).await?;
        Ok(())
    }
}

/// Manages a spawned `aria2c` RPC child process bound to loopback and routed through `SafeHttpProxy`.
pub struct Aria2Process {
    child: Child,
    rpc: Aria2RpcClient,
}

impl Aria2Process {
    pub async fn spawn(aria2_path: &Path, safe_proxy_url: &str) -> Result<Self, HttpError> {
        let port = allocate_ephemeral_loopback_port()?;
        let secret = generate_hex_token(32);
        let args = build_aria2_args(port, &secret, safe_proxy_url);

        let mut cmd = Command::new(aria2_path);
        cmd.args(&args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);

        #[cfg(windows)]
        {
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            cmd.creation_flags(CREATE_NO_WINDOW);
        }

        let child = cmd
            .spawn()
            .map_err(|e| HttpError::Rpc(format!("failed to spawn aria2c: {e}")))?;

        let rpc = Aria2RpcClient::connect(port, secret)?;
        Ok(Self { child, rpc })
    }

    pub fn rpc(&self) -> &Aria2RpcClient {
        &self.rpc
    }

    pub async fn wait_exit(&mut self, timeout: Duration) {
        let _ = tokio::time::timeout(timeout, self.child.wait()).await;
    }

    pub async fn kill(&mut self) {
        let _ = self.child.kill().await;
    }
}

impl Drop for Aria2Process {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}

pub fn build_aria2_args(port: u16, secret: &str, safe_proxy_url: &str) -> Vec<String> {
    vec![
        "--enable-rpc=true".to_string(),
        "--rpc-listen-all=false".to_string(),
        format!("--rpc-listen-port={port}"),
        format!("--rpc-secret={secret}"),
        "--rpc-allow-origin-all=false".to_string(),
        format!("--all-proxy={safe_proxy_url}"),
        "--max-connection-per-server=8".to_string(),
        "--split=8".to_string(),
        "--min-split-size=1M".to_string(),
        "--continue=true".to_string(),
        "--auto-save-interval=60".to_string(),
        "--auto-file-renaming=false".to_string(),
        "--allow-overwrite=true".to_string(),
        "--file-allocation=none".to_string(),
        "--http-accept-gzip=false".to_string(),
        "--summary-interval=0".to_string(),
        "--console-log-level=warn".to_string(),
        "--quiet=true".to_string(),
        format!("--stop-with-process={}", std::process::id()),
    ]
}

fn allocate_ephemeral_loopback_port() -> Result<u16, HttpError> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|e| HttpError::Rpc(format!("failed to allocate RPC port: {e}")))?;
    let port = listener
        .local_addr()
        .map_err(|e| HttpError::Rpc(format!("failed to read allocated RPC port: {e}")))?
        .port();
    drop(listener);
    Ok(port)
}
