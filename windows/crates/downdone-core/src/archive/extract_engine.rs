use super::{
    extractor::{verify_existing_file, ArchiveExtractionEngine},
    index_cache::ArchiveIndexCache,
    models::ArchiveError,
    plan::{ArchiveExtractionPlanStore, EXTRACTION_TEMP_HEADROOM_BYTES},
};
use crate::{
    downloads::{
        engine::{DownloadEngine, DownloadEngineProgress, DownloadExecutionOutcome, JobControl, ProgressSink},
        volume::{DestinationVolumes, SystemVolumes, VOLUME_KEY},
    },
    models::download_job::{DownloadEngineKind, DownloadJob},
    preview::reader::RemoteFileReader,
};
use async_trait::async_trait;
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Arc,
};
use tokio_util::sync::CancellationToken;
use uuid::Uuid;

pub type AvailableSpaceFn = Arc<dyn Fn(&Path) -> Option<u64> + Send + Sync>;

pub fn default_available_space(path: &Path) -> Option<u64> {
    #[cfg(windows)]
    {
        let mut probe = path;
        while !probe.exists() {
            let Some(parent) = probe.parent() else { break };
            probe = parent;
        }
        return crate::local_disks::available_bytes(probe).ok();
    }
    #[cfg(not(windows))]
    {
        let _ = path;
        None
    }
}

pub struct ArchiveExtractionDownloadEngine {
    reader: Arc<RemoteFileReader>,
    plan_store: ArchiveExtractionPlanStore,
    index_cache: Arc<ArchiveIndexCache>,
    volumes: Arc<dyn DestinationVolumes>,
    space_provider: AvailableSpaceFn,
}

impl ArchiveExtractionDownloadEngine {
    pub fn new(
        reader: Arc<RemoteFileReader>,
        plan_store: ArchiveExtractionPlanStore,
        index_cache: Arc<ArchiveIndexCache>,
    ) -> Self {
        Self {
            reader,
            plan_store,
            index_cache,
            volumes: Arc::new(SystemVolumes),
            space_provider: Arc::new(default_available_space),
        }
    }

    pub fn with_volumes_and_space(
        reader: Arc<RemoteFileReader>,
        plan_store: ArchiveExtractionPlanStore,
        index_cache: Arc<ArchiveIndexCache>,
        volumes: Arc<dyn DestinationVolumes>,
        space_provider: AvailableSpaceFn,
    ) -> Self {
        Self {
            reader,
            plan_store,
            index_cache,
            volumes,
            space_provider,
        }
    }
}

#[async_trait]
impl DownloadEngine for ArchiveExtractionDownloadEngine {
    fn kind(&self) -> DownloadEngineKind {
        DownloadEngineKind::ArchiveExtract
    }

    fn supports_pause(&self, _job: &DownloadJob) -> bool {
        true
    }

    fn has_archive_plan(&self, job_id: Uuid) -> bool {
        self.plan_store.has_plan(job_id)
    }

    fn cleanup_removed_job(&self, job: &DownloadJob) {
        self.plan_store.remove(job.persisted.id);
    }

    async fn execute(
        &self,
        job: &DownloadJob,
        control: JobControl,
        on_progress: ProgressSink,
    ) -> DownloadExecutionOutcome {
        let lookup_id = job
            .persisted
            .metadata
            .get("archiveSourcePlanId")
            .and_then(|s| Uuid::parse_str(s).ok())
            .unwrap_or(job.persisted.id);
        let Some(plan) = self.plan_store.load(job.persisted.id).or_else(|| self.plan_store.load(lookup_id)) else {
            return DownloadExecutionOutcome::Failed("Extraction plan is unavailable.".into());
        };
        let target = match plan.target_descriptor.to_remote_target() {
            Ok(t) => t,
            Err(e) => return DownloadExecutionOutcome::Failed(e.to_string()),
        };

        let dest_root = PathBuf::from(&job.persisted.local_path);
        let is_resuming = job
            .persisted
            .metadata
            .get("archiveResume")
            .is_some_and(|v| v == "true");

        let file_entries = plan.file_entries();
        let remaining_uncompressed: u64 = file_entries
            .iter()
            .filter_map(|entry| {
                let mut file_path = dest_root.clone();
                for comp in entry.path.split('/').filter(|s| !s.is_empty()) {
                    file_path.push(comp);
                }
                if (is_resuming || !plan.allow_overwrite) && verify_existing_file(&file_path, entry) {
                    None
                } else {
                    Some(entry.uncompressed_size)
                }
            })
            .fold(0u64, |acc, x| acc.saturating_add(x));

        let required_with_headroom = if remaining_uncompressed > 0 {
            remaining_uncompressed.saturating_add(EXTRACTION_TEMP_HEADROOM_BYTES)
        } else {
            0
        };
        if required_with_headroom > 0 {
            if let Some(avail) = (self.space_provider)(&dest_root) {
                if avail < required_with_headroom {
                    return DownloadExecutionOutcome::Failed(
                        ArchiveError::InsufficientDiskSpace {
                            required: required_with_headroom,
                            available: avail,
                        }
                        .to_string(),
                    );
                }
            }
        }

        let bound_volume = job.persisted.metadata.get(VOLUME_KEY).cloned();
        let volumes = Arc::clone(&self.volumes);
        let verifier_path = dest_root.clone();
        let dest_verifier: Arc<dyn Fn() -> Result<(), ArchiveError> + Send + Sync> =
            Arc::new(move || {
                if let Some(ref expected_vol) = bound_volume {
                    if !volumes.online(expected_vol) {
                        return Err(ArchiveError::OfflineOrUnavailable(
                            "External drive disconnected.".into(),
                        ));
                    }
                    if let Ok(Some(bound)) = volumes.bind(&verifier_path) {
                        if &bound.volume_id != expected_vol {
                            return Err(ArchiveError::OfflineOrUnavailable(
                                "External drive identity mismatch.".into(),
                            ));
                        }
                    }
                }
                Ok(())
            });

        if let Err(err) = dest_verifier() {
            return DownloadExecutionOutcome::Failed(err.to_string());
        }
        if let Err(err) = fs::create_dir_all(&dest_root) {
            return DownloadExecutionOutcome::Failed(err.to_string());
        }

        let total_files = file_entries.len();
        let total_compressed = i64::try_from(plan.total_compressed_bytes).unwrap_or(i64::MAX);
        let total_uncompressed = i64::try_from(plan.total_uncompressed_bytes).unwrap_or(i64::MAX);
        on_progress(DownloadEngineProgress {
            bytes_downloaded: 0,
            total_bytes: (total_compressed > 0).then_some(total_compressed),
            stage: Some("downloading".into()),
            archive_extracted_files: Some(0),
            archive_total_files: Some(total_files),
            archive_uncompressed_written: Some(0),
            archive_uncompressed_total: Some(total_uncompressed),
            ..Default::default()
        });

        let cancel_token = CancellationToken::new();
        let token_for_watch = cancel_token.clone();
        let ctrl_watch = control.clone();
        let watcher = tokio::spawn(async move {
            tokio::select! {
                _ = ctrl_watch.cancelled() => token_for_watch.cancel(),
                _ = ctrl_watch.paused() => token_for_watch.cancel(),
                _ = ctrl_watch.terminated() => token_for_watch.cancel(),
            }
        });

        let index = plan.to_archive_index();
        let entries = plan.entries.clone();
        let allow_overwrite = plan.allow_overwrite;
        let extractor = ArchiveExtractionEngine::new(Arc::clone(&self.reader));
        let progress_cb = Arc::clone(&on_progress);

        let result = extractor
            .extract_with_options(
                &index,
                &entries,
                &target,
                &dest_root,
                allow_overwrite,
                is_resuming,
                Some(&self.index_cache),
                Some(&cancel_token),
                Some(dest_verifier.as_ref()),
                move |p| {
                    let net_total = i64::try_from(p.network_bytes_total).unwrap_or(i64::MAX);
                    let net_rx = i64::try_from(p.network_bytes_received).unwrap_or(i64::MAX);
                    let uncomp_total =
                        i64::try_from(p.decompressed_bytes_total).unwrap_or(i64::MAX);
                    let uncomp_written =
                        i64::try_from(p.decompressed_bytes_written).unwrap_or(i64::MAX);
                    progress_cb(DownloadEngineProgress {
                        bytes_downloaded: net_rx,
                        total_bytes: (net_total > 0).then_some(net_total),
                        stage: Some("downloading".into()),
                        archive_extracted_files: Some(p.completed_files),
                        archive_total_files: Some(p.total_files),
                        archive_uncompressed_written: Some(uncomp_written),
                        archive_uncompressed_total: Some(uncomp_total),
                        archive_current_entry: p.current_entry_name,
                        ..Default::default()
                    });
                },
            )
            .await;

        watcher.abort();

        if control.is_cancelled() {
            return DownloadExecutionOutcome::Cancelled;
        }
        if control.is_paused() || control.is_terminating() {
            return DownloadExecutionOutcome::Paused;
        }

        match result {
            Ok(batch) => {
                let net_rx = i64::try_from(batch.metrics.bytes_transferred).unwrap_or(total_compressed);
                let written: u64 = batch.extracted_files.iter().map(|f| f.bytes_written).sum();
                on_progress(DownloadEngineProgress {
                    bytes_downloaded: net_rx,
                    total_bytes: Some(if net_rx > 0 { net_rx } else { total_compressed }),
                    stage: Some("finishing".into()),
                    archive_extracted_files: Some(total_files),
                    archive_total_files: Some(total_files),
                    archive_uncompressed_written: Some(i64::try_from(written).unwrap_or(i64::MAX)),
                    archive_uncompressed_total: Some(total_uncompressed),
                    ..Default::default()
                });
                DownloadExecutionOutcome::Completed
            }
            Err(ArchiveError::Cancelled) => {
                if control.is_paused() || control.is_terminating() {
                    DownloadExecutionOutcome::Paused
                } else {
                    DownloadExecutionOutcome::Cancelled
                }
            }
            Err(err) => DownloadExecutionOutcome::Failed(err.to_string()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        archive::{
            ArchiveExtractionPlan, ArchiveFilenameEncoding, ArchiveReader, ZipArchiveReader,
        },
        cloud::coordinator::SystemClock,
        downloads::{
            manager::{DownloadManager, DownloadManagerConfig},
            volume::BoundDestination,
            DownloadRequest,
        },
        models::download_job::{DownloadStatus, LinkResourceType},
        platform::SleepProtecting,
        preview::RemoteFileTarget,
        stores::DownloadHistoryStore,
    };
    use flate2::{write::DeflateEncoder, Compression};
    use std::{collections::HashMap, io::Write, sync::Mutex, time::Duration};

    struct TestSleep;
    impl SleepProtecting for TestSleep {
        fn acquire(&self) {}
        fn release(&self) {}
        fn is_active(&self) -> bool {
            false
        }
    }

    #[derive(Default)]
    struct MockVolumes {
        state: Mutex<(bool, String)>,
    }

    impl MockVolumes {
        fn new(online: bool, id: &str) -> Self {
            Self {
                state: Mutex::new((online, id.into())),
            }
        }
        fn set(&self, online: bool, id: &str) {
            *self.state.lock().unwrap() = (online, id.into());
        }
    }

    impl DestinationVolumes for MockVolumes {
        fn bind(&self, destination: &Path) -> std::io::Result<Option<BoundDestination>> {
            let (online, id) = self.state.lock().unwrap().clone();
            if !online {
                return Ok(None);
            }
            Ok(Some(BoundDestination {
                volume_id: id,
                label: Some("USB_SSD".into()),
                path: destination.to_path_buf(),
            }))
        }
        fn online(&self, volume_id: &str) -> bool {
            let (online, id) = self.state.lock().unwrap().clone();
            online && id == volume_id
        }
    }

    fn make_zip(entries: &[(&str, Vec<u8>)]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();
        for (name, payload) in entries {
            let off = out.len() as u32;
            let crc = crc32fast::hash(payload);
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::default());
            enc.write_all(payload).unwrap();
            let comp = enc.finish().unwrap();
            let nb = name.as_bytes();
            out.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes());
            out.extend_from_slice(&0x0800u16.to_le_bytes());
            out.extend_from_slice(&8u16.to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes());
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(comp.len() as u32).to_le_bytes());
            out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            out.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes());
            out.extend_from_slice(nb);
            out.extend_from_slice(&comp);

            cd.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            cd.extend_from_slice(&0x031Eu16.to_le_bytes());
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&0x0800u16.to_le_bytes());
            cd.extend_from_slice(&8u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(comp.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&off.to_le_bytes());
            cd.extend_from_slice(nb);
        }
        let cd_off = out.len() as u32;
        let cd_len = cd.len() as u32;
        let count = entries.len() as u16;
        out.extend_from_slice(&cd);
        out.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&count.to_le_bytes());
        out.extend_from_slice(&cd_len.to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    #[tokio::test]
    async fn extraction_queue_checks_space_external_ssd_recovery_and_privacy() {
        let dir = tempfile::tempdir().unwrap();
        let archive_path = dir.path().join("bundle.zip");
        let payload1 = vec![0x42u8; 32 * 1024];
        let payload2 = vec![0x43u8; 48 * 1024];
        fs::write(
            &archive_path,
            make_zip(&[("a/one.bin", payload1.clone()), ("b/two.bin", payload2.clone())]),
        )
        .unwrap();

        let reader = Arc::new(RemoteFileReader::new(None));
        let zip_reader = ZipArchiveReader::new(Arc::clone(&reader));
        let target = RemoteFileTarget::Local {
            path: archive_path.clone(),
            account_id: "local".into(),
            known_size: None,
            known_modified: None,
        };
        let opened = zip_reader
            .open_index(&target, "bundle.zip", ArchiveFilenameEncoding::Auto, None)
            .await
            .unwrap();

        // 1. Secret rejection on pre-signed URLs / auth headers
        let signed = RemoteFileTarget::Http {
            url: "https://example.com/archive.zip?X-Amz-Signature=deadbeef".into(),
            account_id: "http".into(),
            headers: vec![],
            allow_loopback_for_testing: false,
        };
        assert!(ArchiveExtractionPlan::make(
            Uuid::new_v4(),
            &opened.index,
            opened.index.entries.clone(),
            &signed,
            "Folder",
            false
        )
        .is_err());

        // 2. Insufficient free space fails before extraction starts
        let store = ArchiveExtractionPlanStore::new(dir.path());
        let index_cache = Arc::new(ArchiveIndexCache::with_default_limit(dir.path().join("idx")));
        let low_space_engine = Arc::new(ArchiveExtractionDownloadEngine::with_volumes_and_space(
            Arc::clone(&reader),
            store.clone(),
            Arc::clone(&index_cache),
            Arc::new(MockVolumes::new(true, "vol-1")),
            Arc::new(|_| Some(1024)), // Only 1 KiB free!
        ));
        let low_id = Uuid::new_v4();
        let low_plan = ArchiveExtractionPlan::make(
            low_id,
            &opened.index,
            opened.index.entries.clone(),
            &target,
            "Work/Archives",
            true,
        )
        .unwrap();
        store.save(&low_plan).unwrap();
        let low_dest = dir.path().join("out_low");
        let mut low_job = DownloadJob::new_archive_extract(
            low_id,
            "acc1",
            "yd",
            "yandex-disk",
            "Work/Archives/bundle.zip",
            "bundle.zip (2 items)",
            low_dest.to_string_lossy().into_owned(),
            1024,
            (payload1.len() + payload2.len()) as i64,
            2,
            vec!["a/one.bin".into(), "b/two.bin".into()],
            true,
        );
        low_job.persisted.status = DownloadStatus::Preparing;
        let out_low = low_space_engine
            .execute(
                &low_job,
                JobControl::default(),
                Arc::new(|_| {}),
            )
            .await;
        assert!(matches!(out_low, DownloadExecutionOutcome::Failed(_)));

        // 3. External SSD wait + spoof rejection + reconnect + completion & history privacy
        let vols = Arc::new(MockVolumes::new(false, "vol-ssd-uuid"));
        let ssd_engine = Arc::new(ArchiveExtractionDownloadEngine::with_volumes_and_space(
            Arc::clone(&reader),
            store.clone(),
            Arc::clone(&index_cache),
            vols.clone(),
            Arc::new(|_| Some(10 * 1024 * 1024 * 1024)),
        ));
        let mut engines: HashMap<DownloadEngineKind, Arc<dyn DownloadEngine>> = HashMap::new();
        engines.insert(DownloadEngineKind::ArchiveExtract, ssd_engine);

        let history_store = DownloadHistoryStore::new(dir.path());
        let dm = DownloadManager::with_volumes(
            history_store.clone(),
            Arc::new(TestSleep),
            engines,
            Arc::new(SystemClock),
            DownloadManagerConfig::default(),
            vols.clone(),
        )
        .unwrap();

        let ext_dest = dir.path().join("ssd_out");
        let ext_id = Uuid::new_v4();
        let ext_plan = ArchiveExtractionPlan::make(
            ext_id,
            &opened.index,
            opened.index.entries.clone(),
            &target,
            "Work/Archives",
            true,
        )
        .unwrap();
        store.save(&ext_plan).unwrap();
        let mut meta = std::collections::BTreeMap::new();
        meta.insert(VOLUME_KEY.into(), "vol-ssd-uuid".into());
        meta.insert("archiveJobId".into(), ext_id.to_string());
        meta.insert("archiveExtractedFiles".into(), "0".into());
        meta.insert("archiveTotalFiles".into(), "2".into());
        meta.insert("archiveUncompressedWritten".into(), "0".into());
        meta.insert(
            "archiveUncompressedTotal".into(),
            (payload1.len() + payload2.len()).to_string(),
        );
        if let Ok(paths_json) = serde_json::to_string(&vec!["a/one.bin", "b/two.bin"]) {
            meta.insert("archiveEntryPaths".into(), paths_json);
        }
        let req = DownloadRequest {
            account_id: "acc1".into(),
            remote_name: "yd".into(),
            public_key: None,
            provider_id: "yandex-disk".into(),
            engine_id: DownloadEngineKind::ArchiveExtract,
            direction: crate::models::download_job::JobDirection::Download,
            destination_remote_path: String::new(),
            is_directory: true,
            resource_type: LinkResourceType::Folder,
            source_path: "Work/Archives/bundle.zip".into(),
            name: "bundle.zip (2 items)".into(),
            local_path: ext_dest.to_string_lossy().into_owned(),
            expected_size: Some(1024),
            allow_overwrite: true,
            metadata: meta,
            torrent: None,
            transient_source_url: None,
        };
        // Bind job with specific plan ID via DownloadManager::enqueue_archive_extraction
        let enq_ids = dm.enqueue(vec![req]);
        assert_eq!(enq_ids.len(), 1);
        let job_id = enq_ids[0];
        // Also save plan under assigned job_id
        let mut bound_plan = ext_plan.clone();
        bound_plan.job_id = job_id;
        store.save(&bound_plan).unwrap();

        tokio::time::sleep(Duration::from_millis(80)).await;
        let current = dm.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
        assert_eq!(current.persisted.status, DownloadStatus::WaitingForDisk);

        // Spoofed drive with different UUID stays offline/rejected
        vols.set(true, "vol-SPOOFED");
        dm.refresh_destination_volumes();
        tokio::time::sleep(Duration::from_millis(80)).await;
        let still_waiting = dm.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
        assert_eq!(still_waiting.persisted.status, DownloadStatus::WaitingForDisk);

        // Genuine UUID reconnects -> extracts to completion!
        vols.set(true, "vol-ssd-uuid");
        dm.refresh_destination_volumes();
        for _ in 0..40 {
            let j = dm.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
            if j.persisted.status == DownloadStatus::Completed {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        let completed = dm.jobs().into_iter().find(|j| j.persisted.id == job_id).unwrap();
        assert_eq!(completed.persisted.status, DownloadStatus::Completed);
        assert_eq!(fs::read(ext_dest.join("a/one.bin")).unwrap(), payload1);
        assert_eq!(fs::read(ext_dest.join("b/two.bin")).unwrap(), payload2);
        assert_eq!(completed.history_source_folder().as_deref(), Some("Work/Archives"));

        // Ensure history JSON contains zero secrets / tokens
        let raw_hist = fs::read_to_string(dir.path().join("history.json")).unwrap_or_default();
        assert!(!raw_hist.contains("access_token"));
        assert!(!raw_hist.contains("X-Amz-Signature"));
    }
}
