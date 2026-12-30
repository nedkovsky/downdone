import { spaceJobAction, spaceBulkAction } from '../p2p/spaceDownloads';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { openUrl } from '@tauri-apps/plugin-opener';
import type {
  LocalDisk,
  LocalDirectoryEntry,
  AccountDto,
  AppSettings,
  ArchiveCacheStatsDto,
  ArchiveEntryDto,
  ArchiveExtractRequest,
  ArchiveOpenDto,
  ArchiveSelectionSummaryDto,
  ArchiveTargetDto,
  ReplaceLinkCommitDto,
  ReplaceLinkVerificationDto,
  BrowserDownloadStartedDto,
  CloudProvider,
  ComponentDownloadProgressDto,
  ComponentStatusDto,
  ComponentUpdatesCheckDto,
  CreatedTorrentShareDto,
  DirectoryListingDto,
  DownloadEventDto,
  DownloadJobDto,
  EnqueueHttpRequest,
  EnqueueMediaRequest,
  EnqueueRcloneRequest,
  EnqueueTorrentRequest,
  EnqueueUploadRequest,
  LanMobileSnapshot,
  LanFtpSettings,
  LanFtpPhotoPreview,
  LanNote,
  LanSnapshot,
  ShareFileDetails,
  OAuthPendingResultDto,
  P2pManifest,
  P2pPauseReceiveForResumeParams,
  P2pPreparedSendDto,
  P2pReceiveStartedDto,
  P2pResumeCheckpoint,
  PendingOpenTargetDto,
  PreviewCacheStatsDto,
  PreviewOpenDto,
  PreviewTargetDto,
  ResolvedAnyLinkDto,
  SharedSpaceDetailDto,
  SharedSpaceInviteParsedDto,
  SharedSpaceRelinkDto,
  SharedSpaceSortOrder,
  SharedSpaceSummaryDto,
  SharedSpaceThumbnailDto,
  SpaceLifecycleResultDto,
  P2pConnectivityTestDto,
  TorrentAssociationStatusDto,
  TorrentInspectionDto,
  YtdlpUpdateInfoDto,
} from '../types/ipc';

export const api = {
  listLocalDisks: () => invoke<LocalDisk[]>('list_local_disks'),
  listLocalFolder: (id: string, parts: string[]) => invoke<LocalDirectoryEntry[]>('list_local_folder', { id, parts }),
  openLocalItem: (id: string, parts: string[]) => invoke<void>('open_local_item', { id, parts }),
  localFreeSpace: (path: string) => invoke<number>('local_free_space', { path }),
  lanGetState: () => invoke<LanSnapshot>('lan_get_state'),
  lanAddNote: (text: string) => invoke<LanNote>('lan_add_note', { text }),
  lanDeleteNote: (noteId: string) => invoke<boolean>('lan_delete_note', { noteId }),
  lanSetReceiving: (enabled: boolean) => invoke<void>('lan_set_receiving', { enabled }),
  lanSetBrowsing: (enabled: boolean, sharing: boolean) => invoke<void>('lan_set_browsing', { enabled, sharing }),
  lanSetDeviceName: (name: string) => invoke<LanSnapshot>('lan_set_device_name', { name }),
  lanPickFiles: () => invoke<string[]>('lan_pick_files'),
  lanPickFolder: () => invoke<string | null>('lan_pick_folder'),
  shareFileDetails: (paths: string[]) => invoke<(ShareFileDetails | null)[]>('share_file_details', { paths }),
  lanSendPaths: (peerId: string, paths: string[]) => invoke<string>('lan_send_paths', { peerId, paths }),
  lanSendZip: (peerId: string, paths: string[]) => invoke<string>('lan_send_zip', { peerId, paths }),
  lanCancelTransfer: (transferId: string) => invoke<void>('lan_cancel_transfer', { transferId }),
  lanResumeTransfer: (transferId: string) => invoke<void>('lan_resume_transfer', { transferId }),
  lanForgetResume: (transferId: string) => invoke<void>('lan_forget_resume', { transferId }),
  lanAcceptIncoming: (requestId: string, destinationDir: string | null = null, remember = false) =>
    invoke<void>('lan_accept_incoming', { requestId, destinationDir, remember }),
  lanDismissLastReceived: (transferId: string) => invoke<void>('lan_dismiss_last_received', { transferId }),
  lanForgetTrustedSenders: () => invoke<void>('lan_forget_trusted_senders'),
  lanDeclineIncoming: (requestId: string) => invoke<void>('lan_decline_incoming', { requestId }),
  onLanEvent: (callback: (event: LanSnapshot) => void) =>
    listen<LanSnapshot>('lan:event', (event) => callback(event.payload)),
  lanMobileGetState: () => invoke<LanMobileSnapshot>('lan_mobile_get_state'),
  lanMobileStart: () => invoke<LanMobileSnapshot>('lan_mobile_start'),
  lanMobileStop: () => invoke<void>('lan_mobile_stop'),
  lanMobileSend: (paths: string[]) => invoke<void>('lan_mobile_send', { paths }),
  onLanFtpPhoto: (callback: () => void) =>
    listen<void>('lan:ftp-photo', () => callback()),
  lanFtpLatestPhoto: () => invoke<LanFtpPhotoPreview | null>('lan_ftp_latest_photo'),
  lanFtpGetState: () => invoke<LanFtpSettings | null>('lan_ftp_get_state'),
  lanFtpStart: (destination: string) => invoke<LanFtpSettings>('lan_ftp_start', { destination }),
  lanFtpSetPassword: (password: string) => invoke<LanFtpSettings | null>('lan_ftp_set_password', { password }),
  lanFtpSetDestination: (destination: string) => invoke<LanFtpSettings>('lan_ftp_set_destination', { destination }),
  lanFtpStop: () => invoke<void>('lan_ftp_stop'),
  onLanMobileEvent: (callback: (event: LanMobileSnapshot) => void) =>
    listen<LanMobileSnapshot>('lan:mobile', (event) => callback(event.payload)),

  getSettings: () => invoke<AppSettings>('get_settings'),
  updateSettings: (settings: AppSettings) => invoke<AppSettings>('update_settings', { settings }),
  getNoSleep: () => invoke<boolean>('get_no_sleep'),
  toggleNoSleep: () => invoke<boolean>('toggle_no_sleep'),
  setNoSleep: (enabled: boolean) => invoke<boolean>('set_no_sleep', { enabled }),
  sleepComputer: () => invoke<void>('sleep_computer'),

  pickDownloadFolder: (initialDir: string | null = null) => invoke<string | null>('pick_download_folder', { initialDir }),
  pickFolder: (initialDir: string | null = null) => invoke<string | null>('pick_folder', { initialDir }),
  pickExecutable: (initialDir: string | null = null) => invoke<string | null>('pick_executable', { initialDir }),
  pickTorrentFile: () => invoke<string | null>('pick_torrent_file'),
  pickCookiesFile: () => invoke<string | null>('pick_cookies_file'),
  revealInExplorer: (path: string) => invoke<void>('reveal_in_explorer', { path }),
  checkPathsExist: (paths: string[]) => invoke<boolean[]>('check_paths_exist', { paths }),

  downloadComponent: (id: string) => invoke<ComponentStatusDto>('download_component', { id }),
  downloadMissingComponents: () => invoke<ComponentStatusDto[]>('download_missing_components'),
  removeDownloadedComponent: (id: string) => invoke<ComponentStatusDto>('remove_downloaded_component', { id }),
  onComponentsProgress: (callback: (event: ComponentDownloadProgressDto) => void) =>
    listen<ComponentDownloadProgressDto>('components:progress', (event) => callback(event.payload)),
  listComponents: () => invoke<ComponentStatusDto[]>('list_components'),
  validateAllComponents: () => invoke<ComponentStatusDto[]>('validate_all_components'),
  validateComponent: (id: string) => invoke<ComponentStatusDto>('validate_component', { id }),
  setCustomComponentPath: (id: string, path: string) =>
    invoke<ComponentStatusDto>('set_custom_component_path', { id, path }),
  resetComponentPath: (id: string) => invoke<ComponentStatusDto>('reset_component_path', { id }),

  listAccounts: () => invoke<AccountDto[]>('list_accounts'),
  refreshAccounts: () => invoke<AccountDto[]>('refresh_accounts'),
  connectICloudDrive: () => invoke<AccountDto | null>('connect_icloud_drive'),
  checkAccount: (accountId: string) => invoke<AccountDto>('check_account', { accountId }),
  verifyYandexToken: (token: string) => invoke<void>('verify_yandex_token', { token }),
  addYandexAccount: (displayName: string, token: string) =>
    invoke<AccountDto>('add_yandex_account', { displayName, token }),
  startCloudOAuth: (
    provider: CloudProvider,
    clientId: string | null,
    clientSecret: string | null,
    onedriveDriveType: string | null,
  ) => invoke<OAuthPendingResultDto>('start_cloud_oauth', { provider, clientId, clientSecret, onedriveDriveType }),
  cancelCloudOAuth: () => invoke<void>('cancel_cloud_oauth'),
  completeCloudOAuth: (sessionId: string, displayName: string, reconnectAccountId: string | null = null) =>
    invoke<AccountDto>('complete_cloud_oauth', { sessionId, displayName, reconnectAccountId }),
  renameAccount: (accountId: string, newDisplayName: string) =>
    invoke<AccountDto>('rename_account', { accountId, newDisplayName }),
  deleteAccount: (accountId: string) => invoke<void>('delete_account', { accountId }),
  listDirectory: (accountId: string, remotePath: string) =>
    invoke<DirectoryListingDto>('list_directory', { accountId, remotePath }),
  uploadAuthorizationState: (accountId: string) =>
    invoke<string>('upload_authorization_state', { accountId }),
  enqueueUploads: (request: EnqueueUploadRequest) =>
    invoke<string[]>('enqueue_uploads', { request }),

  listDownloads: () => invoke<DownloadJobDto[]>('list_downloads'),
  enqueueRcloneDownloads: (request: EnqueueRcloneRequest) =>
    invoke<string[]>('enqueue_rclone_downloads', { request }),
  pauseDownload: (jobId: string) => spaceJobAction(jobId, 'pause', () => invoke<void>('pause_download', { jobId })),
  resumeDownload: (jobId: string) => spaceJobAction(jobId, 'resume', () => invoke<void>('resume_download', { jobId })),
  pauseAllDownloads: () => spaceBulkAction('pause', () => invoke<void>('pause_all_downloads')),
  resumeAllDownloads: () => spaceBulkAction('resume', () => invoke<void>('resume_all_downloads')),
  cancelDownload: (jobId: string) => spaceJobAction(jobId, 'cancel', () => invoke<void>('cancel_download', { jobId })),
  cancelAllDownloads: () => spaceBulkAction('cancel', () => invoke<void>('cancel_all_downloads')),
  stopSeeding: (jobId: string) => invoke<void>('stop_seeding', { jobId }),
  retryDownload: (jobId: string) => invoke<string | null>('retry_download', { jobId }),
  redownload: (jobId: string) => invoke<string | null>('redownload', { jobId }),
  removeDownload: (jobId: string) => spaceJobAction(jobId, 'remove', () => invoke<void>('remove_download', { jobId })),
  clearDownloadHistory: () => spaceBulkAction('remove', () => invoke<void>('clear_download_history')),
  clearAttentionDownloads: () => spaceBulkAction('attention', () => invoke<void>('clear_attention_downloads')),
  onDownloadsEvent: (callback: (event: DownloadEventDto) => void) =>
    listen<DownloadEventDto>('downloads:event', (event) => callback(event.payload)),

  extractClipboardLink: (text: string) => invoke<string | null>('extract_clipboard_link', { text }),
  resolveAnyLink: (url: string) => invoke<ResolvedAnyLinkDto>('resolve_any_link', { url }),
  enqueueHttpDownload: (request: EnqueueHttpRequest) => invoke<string>('enqueue_http_download', { request }),
  enqueueMediaDownloads: (request: EnqueueMediaRequest) =>
    invoke<string[]>('enqueue_media_downloads', { request }),

  inspectTorrentFile: (path: string) => invoke<TorrentInspectionDto>('inspect_torrent_file', { path }),
  resolveMagnetMetadata: (magnetUri: string) =>
    invoke<TorrentInspectionDto>('resolve_magnet_metadata', { magnetUri }),
  enqueueTorrentDownload: (request: EnqueueTorrentRequest) =>
    invoke<string>('enqueue_torrent_download', { request }),
  createTorrentShare: (sourcePath: string, trackers: string[] = []) =>
    invoke<CreatedTorrentShareDto>('create_torrent_share', { sourcePath, trackers }),
  clearTorrentMetadataCache: () => invoke<number>('clear_torrent_metadata_cache'),

  importMediaCookies: (platformFamily: string, filePath: string) =>
    invoke<number>('import_media_cookies', { platformFamily, filePath }),
  listMediaCookieFamilies: () => invoke<string[]>('list_media_cookie_families'),
  deleteMediaCookies: (platformFamily: string) =>
    invoke<void>('delete_media_cookies', { platformFamily }),

  p2pPrepareSend: (paths: string[]) => invoke<P2pPreparedSendDto>('p2p_prepare_send', { paths }),
  p2pReadChunk: (sendId: string, fileId: number, offset: number, length: number) =>
    invoke<string>('p2p_read_chunk', { sendId, fileId, offset, length }),
  p2pReadImageForThumbnail: (sendId: string, fileId: number, maxSourceBytes?: number) =>
    invoke<string | null>('p2p_read_image_for_thumbnail', { sendId, fileId, maxSourceBytes }),
  p2pFileSha256: (sendId: string, fileId: number) =>
    invoke<string>('p2p_file_sha256', { sendId, fileId }),
  p2pCloseSend: (sendId: string) => invoke<void>('p2p_close_send', { sendId }),
  p2pBeginReceive: (
    manifest: P2pManifest,
    destinationDir: string,
    jobId: string | null = null,
  ) => invoke<P2pReceiveStartedDto>('p2p_begin_receive', { manifest, destinationDir, jobId }),
  p2pWriteChunk: (receiveId: string, fileId: number, dataBase64: string) =>
    invoke<number>('p2p_write_chunk', { receiveId, fileId, dataBase64 }),
  p2pFinishFile: (receiveId: string, fileId: number, expectedSha256: string) =>
    invoke<void>('p2p_finish_file', { receiveId, fileId, expectedSha256 }),
  p2pFinalizeReceive: (receiveId: string) => invoke<string>('p2p_finalize_receive', { receiveId }),
  p2pAbortReceive: (receiveId: string, errorMessage: string | null = null) =>
    invoke<void>('p2p_abort_receive', { receiveId, errorMessage }),
  p2pUpdateReceiveProgress: (
    receiveId: string,
    downloadedBytes: number,
    speedBytesPerSec: number | null,
  ) => invoke<void>('p2p_update_receive_progress', { receiveId, downloadedBytes, speedBytesPerSec }),
  p2pLoadResumeState: (sessionId: string) =>
    invoke<P2pResumeCheckpoint | null>('p2p_load_resume_state', { sessionId }),
  p2pSaveResumeState: (checkpoint: P2pResumeCheckpoint) =>
    invoke<void>('p2p_save_resume_state', { checkpoint }),
  p2pClearResumeState: (sessionId: string) =>
    invoke<void>('p2p_clear_resume_state', { sessionId }),
  p2pBeginResumeReceive: (sessionId: string, jobId: string | null = null) =>
    invoke<P2pReceiveStartedDto>('p2p_begin_resume_receive', { sessionId, jobId }),
  p2pTailHash: (receiveId: string, fileId: number, offset: number) =>
    invoke<string | null>('p2p_tail_hash', { receiveId, fileId, offset }),
  p2pTruncateReceiveFile: (receiveId: string, fileId: number, offset: number) =>
    invoke<number>('p2p_truncate_receive_file', { receiveId, fileId, offset }),
  p2pPauseReceiveForResume: (params: P2pPauseReceiveForResumeParams) =>
    invoke<void>('p2p_pause_receive_for_resume', { ...params }),
  p2pVerifySenderTailHash: (sendId: string, fileId: number, offset: number, expectedHex: string) =>
    invoke<boolean>('p2p_verify_sender_tail_hash', { sendId, fileId, offset, expectedHex }),

  openBrowserDownload: (url: string, destinationDir: string | null = null) =>
    invoke<void>('open_browser_download', { url, destinationDir }),
  onBrowserDownloadStarted: (callback: (event: BrowserDownloadStartedDto) => void) =>
    listen<BrowserDownloadStartedDto>('browser:download-started', (event) => callback(event.payload)),

  getTorrentAssociationStatus: () =>
    invoke<TorrentAssociationStatusDto>('get_torrent_association_status'),
  registerTorrentAssociation: () =>
    invoke<TorrentAssociationStatusDto>('register_torrent_association'),
  takePendingOpenTarget: () => invoke<PendingOpenTargetDto | null>('take_pending_open_target'),
  onOpenTarget: (callback: () => void) =>
    listen('app:open-target', () => callback()),

  checkYtdlpUpdate: () => invoke<YtdlpUpdateInfoDto>('check_ytdlp_update'),
  checkComponentUpdates: (force = false) =>
    invoke<ComponentUpdatesCheckDto>('check_component_updates', { force }),
  updateComponent: (id: string) => invoke<ComponentStatusDto>('update_component', { id }),
  updateAllComponents: () => invoke<ComponentStatusDto[]>('update_all_components'),

  hideToTray: () => invoke<void>('hide_to_tray'),
  quitApp: () => invoke<void>('quit_app'),
  updateTrayLabels: (openLabel: string, phoneLabel: string, quitLabel: string) =>
    invoke<void>('update_tray_labels', { openLabel, phoneLabel, quitLabel }),
  onCloseRequested: (callback: () => void) =>
    listen<void>('app:close-requested', () => callback()),

  openUrl,
  previewOpen: (target: PreviewTargetDto, forceDownload = false) =>
    invoke<PreviewOpenDto>('preview_open', { target, forceDownload }),
  previewCancel: () => invoke<void>('preview_cancel'),
  previewPrefetch: (targets: PreviewTargetDto[]) =>
    invoke<void>('preview_prefetch', { targets }),
  previewCacheStats: () => invoke<PreviewCacheStatsDto>('preview_cache_stats'),
  previewCacheClear: () => invoke<number>('preview_cache_clear'),

  archiveOpen: (target: ArchiveTargetDto, encoding?: string) =>
    invoke<ArchiveOpenDto>('archive_open', { target, encoding }),
  archiveCancelOpen: () => invoke<void>('archive_cancel_open'),
  archiveListDir: (sessionId: string, folderPath: string) =>
    invoke<ArchiveEntryDto[]>('archive_list_dir', { sessionId, folderPath }),
  archiveSearch: (sessionId: string, query: string) =>
    invoke<ArchiveEntryDto[]>('archive_search', { sessionId, query }),
  archiveSelectionSummary: (sessionId: string, selectedIds: string[]) =>
    invoke<ArchiveSelectionSummaryDto>('archive_selection_summary', { sessionId, selectedIds }),
  archiveRedecodeEncoding: (sessionId: string, encoding: string, currentFolder: string) =>
    invoke<[string, ArchiveEntryDto[]]>('archive_redecode_encoding', {
      sessionId,
      encoding,
      currentFolder,
    }),
  archiveClose: (sessionId: string) => invoke<void>('archive_close', { sessionId }),
  archiveCacheStats: () => invoke<ArchiveCacheStatsDto>('archive_cache_stats'),
  archiveCacheClear: () => invoke<number>('archive_cache_clear'),
  archiveCheckConflicts: (sessionId: string, selectedIds: string[], destinationDir: string) =>
    invoke<number>('archive_check_conflicts', { sessionId, selectedIds, destinationDir }),
  archiveExtract: (request: ArchiveExtractRequest) =>
    invoke<string[]>('archive_extract', { request }),

  verifyReplaceDownloadLink: (
    jobId: string,
    candidateUrl: string,
    allowFullPrefixRead = false,
    sourcePageUrl: string | null = null,
    isCapabilitySecret = false,
  ) =>
    invoke<ReplaceLinkVerificationDto>('verify_replace_download_link', {
      jobId,
      candidateUrl,
      allowFullPrefixRead,
      sourcePageUrl,
      isCapabilitySecret,
    }),
  commitReplaceDownloadLink: (sessionId: string) =>
    invoke<ReplaceLinkCommitDto>('commit_replace_download_link', { sessionId }),
  restartDownloadWithNewLink: (
    jobId: string,
    candidateUrl: string,
    confirmed: boolean,
    sourcePageUrl: string | null = null,
    isCapabilitySecret = false,
  ) =>
    invoke<ReplaceLinkCommitDto>('restart_download_with_new_link', {
      jobId,
      candidateUrl,
      confirmed,
      sourcePageUrl,
      isCapabilitySecret,
    }),
  cancelReplaceDownloadLink: (
    sessionId: string | null,
    browserSessionId: string | null,
  ) => invoke<void>('cancel_replace_download_link', { sessionId, browserSessionId }),
  openBrowserForReplaceLink: (jobId: string, url: string) =>
    invoke<string>('open_browser_for_replace_link', { jobId, url }),
  onReplaceLinkCaptured: (callback: (dto: ReplaceLinkVerificationDto) => void) =>
    listen<ReplaceLinkVerificationDto>('replace-link:captured', (event) => callback(event.payload)),
  spacesList: () => invoke<SharedSpaceSummaryDto[]>('spaces_list'),
  spacesCreate: (title: string, mode: 'folder' | 'board', lifetimeSeconds: number | null = null) =>
    invoke<SharedSpaceDetailDto>('spaces_create', { title, mode, lifetimeSeconds }),
  spacesGetDetail: (
    spaceId: string,
    parentFolderId: string | null = null,
    searchQuery = '',
    sortOrder: SharedSpaceSortOrder = 'name',
    ascending = true,
  ) =>
    invoke<SharedSpaceDetailDto>('spaces_get_detail', {
      spaceId,
      parentFolderId,
      searchQuery,
      sortOrder,
      ascending,
    }),
  spacesPublishPaths: (spaceId: string, paths: string[], parentFolderId: string | null = null) =>
    invoke<SharedSpaceDetailDto>('spaces_publish_paths', { spaceId, paths, parentFolderId }),
  spacesRelinkItem: (spaceId: string, itemId: string, candidatePath: string) =>
    invoke<SharedSpaceRelinkDto>('spaces_relink_item', { spaceId, itemId, candidatePath }),
  spacesUnpublishItem: (spaceId: string, itemId: string) =>
    invoke<SharedSpaceDetailDto>('spaces_unpublish_item', { spaceId, itemId }),
  spacesRotateInvite: (spaceId: string) =>
    invoke<SharedSpaceDetailDto>('spaces_rotate_invite', { spaceId }),
  spacesSetViewMode: (spaceId: string, view: 'list' | 'board') =>
    invoke<SharedSpaceDetailDto>('spaces_set_view_mode', { spaceId, view }),
  spacesSetManualApproval: (spaceId: string, enabled: boolean) =>
    invoke<SharedSpaceSummaryDto>('spaces_set_manual_approval', { spaceId, enabled }),
  spacesParseInviteLink: (rawUrl: string) =>
    invoke<SharedSpaceInviteParsedDto>('spaces_parse_invite_link', { rawUrl }),
  spacesCreateNote: (
    spaceId: string,
    title: string,
    noteText: string,
    parentFolderId: string | null = null,
    boardX: number | null = null,
    boardY: number | null = null,
  ) =>
    invoke<SharedSpaceDetailDto>('spaces_create_note', {
      spaceId,
      title,
      noteText,
      parentFolderId,
      boardX,
      boardY,
    }),
  spacesUpdateNote: (spaceId: string, itemId: string, noteText: string) =>
    invoke<SharedSpaceDetailDto>('spaces_update_note', { spaceId, itemId, noteText }),
  spacesCreateLink: (
    spaceId: string,
    title: string,
    url: string,
    parentFolderId: string | null = null,
    boardX: number | null = null,
    boardY: number | null = null,
  ) =>
    invoke<SharedSpaceDetailDto>('spaces_create_link', {
      spaceId,
      title,
      url,
      parentFolderId,
      boardX,
      boardY,
    }),
  spacesMoveBoardItem: (
    spaceId: string,
    itemId: string,
    x: number,
    y: number,
    width: number | null = null,
    height: number | null = null,
    zIndex: number | null = null,
  ) =>
    invoke<SharedSpaceDetailDto>('spaces_move_board_item', {
      spaceId,
      itemId,
      x,
      y,
      width,
      height,
      zIndex,
    }),
  spacesGetItemThumbnail: (spaceId: string, itemId: string) =>
    invoke<SharedSpaceThumbnailDto | null>('spaces_get_item_thumbnail', { spaceId, itemId }),
  spacesApproveMember: (spaceId: string, targetDeviceId: string, role: 'member' | 'viewer') =>
    invoke<SharedSpaceDetailDto>('spaces_approve_member', { spaceId, targetDeviceId, role }),
  spacesRevokeMember: (spaceId: string, targetDeviceId: string) =>
    invoke<SharedSpaceDetailDto>('spaces_revoke_member', { spaceId, targetDeviceId }),
  spacesChangeMemberRole: (
    spaceId: string,
    targetDeviceId: string,
    newRole: 'member' | 'viewer',
  ) => invoke<SharedSpaceDetailDto>('spaces_change_member_role', { spaceId, targetDeviceId, newRole }),
  spacesPauseSpace: (spaceId: string) =>
    invoke<SpaceLifecycleResultDto>('spaces_pause_space', { spaceId }),
  spacesReopenSpace: (spaceId: string) =>
    invoke<SpaceLifecycleResultDto>('spaces_reopen_space', { spaceId }),
  spacesSaveSpace: (spaceId: string, keepDeviceIds: string[] = []) =>
    invoke<SpaceLifecycleResultDto>('spaces_save_space', { spaceId, keepDeviceIds }),
  spacesCloseSpace: (spaceId: string, reason: string | null = null) =>
    invoke<SpaceLifecycleResultDto>('spaces_close_space', { spaceId, reason }),
  spacesLeaveSpace: (spaceId: string) =>
    invoke<void>('spaces_leave_space', { spaceId }),
  testP2pConnectivity: (checkBackupStun: boolean, checkRouter: boolean) =>
    invoke<P2pConnectivityTestDto>('test_p2p_connectivity', { checkBackupStun, checkRouter }),
};
