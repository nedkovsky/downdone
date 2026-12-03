use super::{empty, id_matches, response, Bridge, Pairing, Response};
use futures_util::{stream, StreamExt};
use http_body_util::{BodyExt, StreamBody};
use hyper::{
    body::{Frame, Incoming},
    header, Method, Request, StatusCode,
};
use std::{io, sync::Arc};
use tokio::{
    fs::File,
    io::{AsyncReadExt, AsyncSeekExt},
};
use tokio_util::io::ReaderStream;

impl Bridge {
    pub(super) async fn download(
        self: Arc<Self>,
        request: Request<Incoming>,
        id: &str,
        preview: bool,
    ) -> Response {
        let selected = {
            let state = self.state.lock().unwrap();
            let Pairing::Connected(session) = &*state else {
                return empty(StatusCode::NOT_FOUND);
            };
            session
                .downloads
                .iter()
                .find(|(file_id, _)| id_matches(*file_id, id))
                .map(|(_, file)| file.clone())
        };
        let Some(shared) = selected else {
            return empty(StatusCode::NOT_FOUND);
        };
        let content_type = if preview {
            let Some(mime) = shared.image_type else {
                return empty(StatusCode::NOT_FOUND);
            };
            mime
        } else if shared.is_archive() {
            "application/zip"
        } else {
            "application/octet-stream"
        };
        let Ok(metadata) = tokio::fs::symlink_metadata(&shared.path).await else {
            return empty(StatusCode::NOT_FOUND);
        };
        if !metadata.is_file() || metadata.len() != shared.size {
            return empty(StatusCode::NOT_FOUND);
        }
        let Ok(mut file) = File::open(&shared.path).await else {
            return empty(StatusCode::NOT_FOUND);
        };
        let requested_range = request.headers().get(header::RANGE);
        let (start, length, partial) = if let Some(raw) = requested_range {
            let Some((start, length)) = raw
                .to_str()
                .ok()
                .and_then(|raw| byte_range(raw, shared.size))
            else {
                let mut response = empty(StatusCode::RANGE_NOT_SATISFIABLE);
                response.headers_mut().insert(
                    header::CONTENT_RANGE,
                    format!("bytes */{}", shared.size).parse().unwrap(),
                );
                return response;
            };
            if file.seek(io::SeekFrom::Start(start)).await.is_err() {
                return empty(StatusCode::NOT_FOUND);
            }
            (start, length, true)
        } else {
            (0, shared.size, false)
        };
        let status = if partial {
            StatusCode::PARTIAL_CONTENT
        } else {
            StatusCode::OK
        };
        let mut response = if request.method() == Method::HEAD {
            empty(status)
        } else {
            let reader = ReaderStream::with_capacity(file.take(length), 128 * 1024);
            let activity = self.activity();
            let body = stream::unfold(
                (reader, shared.clone(), activity),
                |(mut reader, shared, activity)| async move {
                    reader
                        .next()
                        .await
                        .map(|chunk| (chunk.map(Frame::data), (reader, shared, activity)))
                },
            );
            response(status, StreamBody::new(body).boxed_unsync())
        };
        let headers = response.headers_mut();
        headers.insert(header::CONTENT_TYPE, content_type.parse().unwrap());
        headers.insert(header::CONTENT_LENGTH, length.to_string().parse().unwrap());
        headers.insert(header::ACCEPT_RANGES, "bytes".parse().unwrap());
        if partial {
            headers.insert(
                header::CONTENT_RANGE,
                format!("bytes {}-{}/{}", start, start + length - 1, shared.size)
                    .parse()
                    .unwrap(),
            );
        }
        if !preview {
            let fallback = shared
                .name
                .chars()
                .map(|c| {
                    if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_' | ' ') {
                        c
                    } else {
                        '_'
                    }
                })
                .collect::<String>();
            let encoded = shared
                .name
                .bytes()
                .map(|byte| {
                    if byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'-' | b'_') {
                        char::from(byte).to_string()
                    } else {
                        format!("%{byte:02X}")
                    }
                })
                .collect::<String>();
            headers.insert(
                header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{fallback}\"; filename*=UTF-8''{encoded}")
                    .parse()
                    .unwrap(),
            );
        }
        response
    }
}

pub(super) fn byte_range(header: &str, size: u64) -> Option<(u64, u64)> {
    if size == 0 {
        return None;
    }
    let (start, end) = header.strip_prefix("bytes=")?.split_once('-')?;
    if start.is_empty() {
        let length = end.parse::<u64>().ok()?.min(size);
        return (length > 0).then_some((size - length, length));
    }
    let start = start.parse::<u64>().ok()?;
    let end = if end.is_empty() {
        size - 1
    } else {
        end.parse::<u64>().ok()?.min(size - 1)
    };
    (start <= end).then(|| (start, end - start + 1))
}
