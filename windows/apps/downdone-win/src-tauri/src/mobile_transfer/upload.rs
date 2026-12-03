use super::{
    empty, header_is, id_matches, json, read_json, Bridge, FileOffer, Pairing, Response, Upload,
    UploadInfo, TRANSFER_TIMEOUT,
};
use downdone_core::{
    lan::staging::{validate_component, Staging},
    models::download_job::{DownloadEngineKind, DownloadStatus, LinkResourceType},
};
use http_body_util::BodyExt;
use hyper::{body::Incoming, header, Request, StatusCode};
use std::{
    io::{self, ErrorKind},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{fs::File, io::AsyncWriteExt, time::timeout};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

impl Bridge {
    pub(super) async fn offer(self: Arc<Self>, request: Request<Incoming>) -> Response {
        let Some(offer) = read_json::<FileOffer>(request).await else {
            return empty(StatusCode::BAD_REQUEST);
        };
        if offer.size > i64::MAX as u64 || validate_component(&offer.name).is_err() {
            return empty(StatusCode::BAD_REQUEST);
        }
        let Some(controller) = self.controller.upgrade() else {
            return empty(StatusCode::SERVICE_UNAVAILABLE);
        };
        let info = UploadInfo {
            id: Uuid::new_v4(),
            name: offer.name,
            size: offer.size,
            state: "waiting",
        };
        let cancellation = self.shutdown.child_token();
        let started = CancellationToken::new();
        let (approval, mut desktop_cancel) = {
            let mut state = self.state.lock().unwrap();
            let Pairing::Connected(session) = &mut *state else {
                return empty(StatusCode::NOT_FOUND);
            };
            if self.shutdown.is_cancelled()
                || session.upload.as_ref().is_some_and(|upload| {
                    matches!(upload.info.state, "waiting" | "accepted" | "receiving")
                })
            {
                return empty(StatusCode::CONFLICT);
            }
            let Ok(channels) = controller.lan.request_mobile_upload(
                info.id,
                session.peer_name.clone(),
                info.name.clone(),
                info.size,
                session
                    .trusted_destination
                    .as_ref()
                    .filter(|dir| dir.is_dir())
                    .cloned(),
            ) else {
                return empty(StatusCode::SERVICE_UNAVAILABLE);
            };
            session.upload = Some(Upload {
                info: info.clone(),
                allowed_path: None,
                cancellation: cancellation.clone(),
                started: started.clone(),
            });
            self.publish(session);
            channels
        };
        let bridge = self.clone();
        let id = info.id;
        tokio::spawn(async move {
            let decision = tokio::select! {
                _ = cancellation.cancelled() => None,
                _ = &mut desktop_cancel => None,
                selection = timeout(Duration::from_secs(75), approval) => selection.ok().and_then(Result::ok).flatten(),
            };
            if let Some(destination) = decision {
                if !bridge.accept(id, destination) {
                    bridge.finish_upload(id, Err(cancelled()), "declined");
                    return;
                }
                tokio::select! {
                    biased;
                    _ = started.cancelled() => {
                        tokio::select! {
                            _ = &mut desktop_cancel => cancellation.cancel(),
                            _ = cancellation.cancelled() => {},
                        }
                    }
                    _ = cancellation.cancelled() => bridge.finish_upload(id, Err(cancelled()), "declined"),
                    _ = &mut desktop_cancel => bridge.finish_upload(id, Err(cancelled()), "declined"),
                    _ = tokio::time::sleep(Duration::from_secs(60)) => {
                        let expire = bridge.expire_upload_start(id);
                        if expire {
                            bridge.finish_upload(id, Err(io::Error::new(ErrorKind::TimedOut, "Phone did not start the upload")), "failed");
                        }
                    }
                }
            } else {
                bridge.finish_upload(id, Err(cancelled()), "declined");
            }
        });
        json(&serde_json::json!({ "id": info.id }))
    }

    fn accept(&self, id: Uuid, destination: PathBuf) -> bool {
        let mut state = self.state.lock().unwrap();
        let Pairing::Connected(session) = &mut *state else {
            return false;
        };
        let Some(upload) = session
            .upload
            .as_mut()
            .filter(|upload| upload.info.id == id)
        else {
            return false;
        };
        if upload.info.state != "waiting" || upload.cancellation.is_cancelled() {
            return false;
        }
        upload.info.state = "accepted";
        upload.allowed_path = Some(destination);
        self.publish(session);
        true
    }

    fn expire_upload_start(&self, id: Uuid) -> bool {
        let state = self.state.lock().unwrap();
        let Pairing::Connected(session) = &*state else {
            return false;
        };
        let Some(upload) = session
            .upload
            .as_ref()
            .filter(|upload| upload.info.id == id)
        else {
            return false;
        };
        if upload.info.state == "accepted" {
            upload.cancellation.cancel();
            return true;
        }
        false
    }

    pub(super) fn cancel_upload(&self, raw_id: &str) -> Response {
        let state = self.state.lock().unwrap();
        let Pairing::Connected(session) = &*state else {
            return empty(StatusCode::NOT_FOUND);
        };
        let Some(upload) = session
            .upload
            .as_ref()
            .filter(|upload| id_matches(upload.info.id, raw_id))
        else {
            return empty(StatusCode::NOT_FOUND);
        };
        upload.cancellation.cancel();
        empty(StatusCode::NO_CONTENT)
    }

    pub(super) async fn upload(
        self: Arc<Self>,
        request: Request<Incoming>,
        raw_id: &str,
    ) -> Response {
        let Some(length) = request
            .headers()
            .get(header::CONTENT_LENGTH)
            .and_then(|value| value.to_str().ok())
            .and_then(|value| value.parse::<u64>().ok())
        else {
            return empty(StatusCode::LENGTH_REQUIRED);
        };
        if request.headers().contains_key(header::TRANSFER_ENCODING)
            || !header_is(&request, "content-type", "application/octet-stream")
        {
            return empty(StatusCode::BAD_REQUEST);
        }
        let (info, destination, cancellation) = {
            let mut state = self.state.lock().unwrap();
            let Pairing::Connected(session) = &mut *state else {
                return empty(StatusCode::NOT_FOUND);
            };
            let Some(upload) = session
                .upload
                .as_mut()
                .filter(|upload| id_matches(upload.info.id, raw_id))
            else {
                return empty(StatusCode::NOT_FOUND);
            };
            if upload.info.state != "accepted" || upload.cancellation.is_cancelled() {
                return empty(StatusCode::CONFLICT);
            }
            if upload.info.size != length {
                return empty(StatusCode::BAD_REQUEST);
            }
            let Some(destination) = upload.allowed_path.take() else {
                return empty(StatusCode::CONFLICT);
            };
            upload.info.state = "receiving";
            upload.started.cancel();
            let values = (
                upload.info.clone(),
                destination,
                upload.cancellation.clone(),
            );
            self.publish(session);
            values
        };
        // The worker owns the staging file even if Hyper drops the request future.
        let worker = tokio::spawn(async move {
            let id = info.id;
            let result = self
                .receive_file(request.into_body(), info.clone(), destination, cancellation)
                .await;
            match result {
                Ok(path) => {
                    self.record_completed(&info, &path);
                    self.finish_upload(id, Ok(path), "completed");
                    true
                }
                Err(error) => {
                    let status = if error.kind() == ErrorKind::Interrupted {
                        "declined"
                    } else {
                        "failed"
                    };
                    self.finish_upload(id, Err(error), status);
                    false
                }
            }
        });
        if matches!(worker.await, Ok(true)) {
            empty(StatusCode::NO_CONTENT)
        } else {
            empty(StatusCode::BAD_REQUEST)
        }
    }

    async fn receive_file(
        self: &Arc<Self>,
        mut body: Incoming,
        info: UploadInfo,
        destination: PathBuf,
        cancellation: CancellationToken,
    ) -> io::Result<PathBuf> {
        let _activity = self.activity();
        let controller = self
            .controller
            .upgrade()
            .ok_or_else(|| io::Error::new(ErrorKind::Interrupted, "DownDone closed"))?;
        let name = info.name.clone();
        let (staging, file) = tokio::task::spawn_blocking(move || {
            std::fs::create_dir_all(&destination)?;
            let staging = Staging::new(&destination)?;
            let file = staging.create_file(&name)?;
            Ok::<_, io::Error>((staging, file))
        })
        .await
        .map_err(io::Error::other)??;
        let mut file = File::from_std(file);
        let mut bytes = 0u64;
        let mut last_update = Instant::now();
        while let Some(frame) = tokio::select! {
            _ = cancellation.cancelled() => return Err(cancelled()),
            frame = timeout(TRANSFER_TIMEOUT, body.frame()) => frame?,
        } {
            let data = frame.map_err(io::Error::other)?.into_data().map_err(|_| {
                io::Error::new(ErrorKind::InvalidData, "unexpected upload trailers")
            })?;
            bytes = bytes
                .checked_add(data.len() as u64)
                .filter(|bytes| *bytes <= info.size)
                .ok_or_else(|| {
                    io::Error::new(ErrorKind::InvalidData, "upload exceeds announced size")
                })?;
            file.write_all(&data).await?;
            if last_update.elapsed() >= Duration::from_millis(150) || bytes == info.size {
                controller
                    .lan
                    .mobile_transfer_progress(info.id, bytes, info.size, &info.name);
                last_update = Instant::now();
            }
        }
        if bytes != info.size {
            return Err(io::Error::new(
                ErrorKind::UnexpectedEof,
                "upload was incomplete",
            ));
        }
        file.flush().await?;
        drop(file);
        if cancellation.is_cancelled() {
            return Err(cancelled());
        }
        tokio::task::spawn_blocking(move || staging.publish(&info.name, false))
            .await
            .map_err(io::Error::other)?
    }

    fn finish_upload(&self, id: Uuid, result: io::Result<PathBuf>, status: &'static str) {
        let mut state = self.state.lock().unwrap();
        let Pairing::Connected(session) = &mut *state else {
            return;
        };
        let Some(upload) = session
            .upload
            .as_mut()
            .filter(|upload| upload.info.id == id)
        else {
            return;
        };
        if !matches!(upload.info.state, "waiting" | "accepted" | "receiving") {
            return;
        }
        upload.info.state = status;
        upload.cancellation.cancel();
        if let Some(controller) = self.controller.upgrade() {
            controller.lan.finish_mobile_upload(id, result);
        }
        self.publish(session);
    }

    fn record_completed(&self, info: &UploadInfo, path: &Path) {
        if let Some(controller) = self.controller.upgrade() {
            controller.downloads.update_external_job(info.id, |job| {
                let bytes = info.size as i64;
                let completed = chrono::Utc::now();
                job.persisted.name = info.name.clone();
                job.persisted.local_path = path.to_string_lossy().into_owned();
                job.persisted.resource_type = LinkResourceType::File;
                job.persisted.provider_id = "lan-share".into();
                job.persisted.provider_label = Some("DownDone LAN".into());
                job.persisted.engine_id = DownloadEngineKind::LanShare;
                job.persisted.expected_size = Some(bytes);
                job.persisted.total_bytes = Some(bytes);
                job.persisted.bytes_downloaded = bytes;
                job.persisted.status = DownloadStatus::Completed;
                job.persisted.completed_at = Some(completed);
            });
        }
    }
}

fn cancelled() -> io::Error {
    io::Error::new(ErrorKind::Interrupted, "phone upload cancelled")
}
