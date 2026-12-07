use super::{Bridge, Response};
use base64::{engine::general_purpose::STANDARD, Engine};
use hyper::{header, Request, StatusCode};
use hyper_util::rt::TokioIo;
use ring::digest::{Context, SHA1_FOR_LEGACY_USE_ONLY};
use std::{
    io::{self, ErrorKind},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
    sync::mpsc,
    time::{interval, timeout},
};

const PING_EVERY: Duration = Duration::from_secs(20);
const READ_TIMEOUT: Duration = Duration::from_secs(45);
const WRITE_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) fn upgrade(
    mut request: Request<hyper::body::Incoming>,
    bridge: Arc<Bridge>,
) -> Response {
    if !super::header_is(&request, "upgrade", "websocket")
        || !request
            .headers()
            .get_all(header::CONNECTION)
            .iter()
            .any(|value| {
                value.to_str().is_ok_and(|value| {
                    value
                        .split(',')
                        .any(|token| token.trim().eq_ignore_ascii_case("upgrade"))
                })
            })
        || !super::header_is(&request, "sec-websocket-version", "13")
    {
        return super::empty(StatusCode::BAD_REQUEST);
    }
    let Ok(socket_slot) = bridge.sockets.clone().try_acquire_owned() else {
        return super::empty(StatusCode::SERVICE_UNAVAILABLE);
    };
    let Some(key) = request.headers().get(header::SEC_WEBSOCKET_KEY) else {
        return super::empty(StatusCode::BAD_REQUEST);
    };
    if !STANDARD
        .decode(key.as_bytes())
        .is_ok_and(|bytes| bytes.len() == 16)
    {
        return super::empty(StatusCode::BAD_REQUEST);
    }
    let mut digest = Context::new(&SHA1_FOR_LEGACY_USE_ONLY);
    digest.update(key.as_bytes());
    digest.update(b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    let accept = STANDARD.encode(digest.finish());
    let on_upgrade = hyper::upgrade::on(&mut request);

    tokio::spawn(async move {
        let _socket_slot = socket_slot;
        if let Ok(Ok(stream)) = timeout(WRITE_TIMEOUT, on_upgrade).await {
            let _ = run(TokioIo::new(stream), bridge).await;
        }
    });

    let mut response = super::empty(StatusCode::SWITCHING_PROTOCOLS);
    response
        .headers_mut()
        .insert(header::CONNECTION, "Upgrade".parse().unwrap());
    response
        .headers_mut()
        .insert(header::UPGRADE, "websocket".parse().unwrap());
    response
        .headers_mut()
        .insert(header::SEC_WEBSOCKET_ACCEPT, accept.parse().unwrap());
    response
}

async fn run(stream: impl AsyncRead + AsyncWrite + Unpin, bridge: Arc<Bridge>) -> io::Result<()> {
    let _activity = bridge.activity();
    let (mut reader, mut writer) = tokio::io::split(stream);
    let (pong_tx, mut pong_rx) = mpsc::channel(4);
    let read = async {
        loop {
            let (opcode, data) = timeout(READ_TIMEOUT, read_control(&mut reader)).await??;
            match opcode {
                0x8 => return Ok(()),
                0x9 => pong_tx.try_send(data).map_err(io::Error::other)?,
                0xA => {}
                _ => {
                    return Err(io::Error::new(
                        ErrorKind::InvalidData,
                        "WebSocket control frame expected",
                    ))
                }
            }
        }
    };
    let write = async {
        let mut updates = bridge.events.subscribe();
        let mut lan_updates = bridge.lan_subscribe();
        let mut last_lan_notes = lan_updates
            .as_mut()
            .map(|rx| rx.borrow_and_update().notes.clone())
            .unwrap_or_default();
        let initial = serde_json::to_vec(&*updates.borrow_and_update())?;
        timeout(WRITE_TIMEOUT, send_frame(&mut writer, 0x1, &initial)).await??;
        let mut heartbeat = interval(PING_EVERY);
        heartbeat.tick().await;
        loop {
            tokio::select! {
                result = updates.changed() => {
                    result.map_err(io::Error::other)?;
                    let json = serde_json::to_vec(&*updates.borrow_and_update())?;
                    timeout(WRITE_TIMEOUT, send_frame(&mut writer, 0x1, &json)).await??;
                }
                result = async {
                    match lan_updates.as_mut() {
                        Some(rx) => rx.changed().await,
                        None => std::future::pending().await,
                    }
                } => {
                    match result {
                        Ok(()) => {
                            if let Some(rx) = lan_updates.as_mut() {
                                let current_notes = rx.borrow_and_update().notes.clone();
                                if current_notes != last_lan_notes {
                                    last_lan_notes = current_notes;
                                    bridge.publish_current();
                                }
                            }
                        }
                        Err(_) => {
                            lan_updates = None;
                        }
                    }
                }
                Some(payload) = pong_rx.recv() => timeout(WRITE_TIMEOUT, send_frame(&mut writer, 0xA, &payload)).await??,
                _ = heartbeat.tick() => timeout(WRITE_TIMEOUT, send_frame(&mut writer, 0x9, &[])).await??,
            }
        }
    };
    tokio::select! {
        result = read => result,
        result = write => result,
        _ = bridge.shutdown.cancelled() => Ok(()),
    }
}

async fn read_control(reader: &mut (impl AsyncRead + Unpin)) -> io::Result<(u8, Vec<u8>)> {
    let first = reader.read_u8().await?;
    let second = reader.read_u8().await?;
    let length = second & 0x7f;
    if !matches!(first, 0x88..=0x8A) || second & 0x80 == 0 || length > 125 {
        return Err(io::Error::new(
            ErrorKind::InvalidData,
            "malformed WebSocket control frame",
        ));
    }
    let mut mask = [0u8; 4];
    reader.read_exact(&mut mask).await?;
    let mut data = vec![0u8; length as usize];
    reader.read_exact(&mut data).await?;
    for (index, byte) in data.iter_mut().enumerate() {
        *byte ^= mask[index % 4];
    }
    Ok((first & 0x0f, data))
}

async fn send_frame(
    writer: &mut (impl AsyncWrite + Unpin),
    opcode: u8,
    data: &[u8],
) -> io::Result<()> {
    let mut header = vec![0x80 | opcode];
    if data.len() <= 125 {
        header.push(data.len() as u8);
    } else if let Ok(length) = u16::try_from(data.len()) {
        header.push(126);
        header.extend_from_slice(&length.to_be_bytes());
    } else {
        header.push(127);
        header.extend_from_slice(&(data.len() as u64).to_be_bytes());
    }
    writer.write_all(&header).await?;
    writer.write_all(data).await?;
    writer.flush().await
}
