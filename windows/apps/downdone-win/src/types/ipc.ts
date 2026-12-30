import type { LanguageSetting } from '../i18n/translations';

export interface CommandError {
  code: string;
  message: string;
  retryAfterSeconds: number | null;
}

export interface ComponentDownloadProgressDto {
  id: string;
  stage: string;
  downloadedBytes: number;
  totalBytes: number | null;
  message: string | null;
}

export interface ComponentStatusDto {
  id: string;
  displayName: string;
  state: string;
  source: string;
  version: string | null;
  path: string | null;
  architecture: string | null;
  integrity: string;
  message: string | null;
  hasCustomPath: boolean;
}

export interface AccountDto {
  id: string;
  displayName: string;
  provider: string;
  remoteName: string;
  source: string;
  isDeletable: boolean;
  status: string;
  errorMessage: string | null;
  backoffRemainingSeconds: number | null;
  needsReconnect: boolean;
  uploadAuthorization: 'available' | 'requiresReconnect' | 'unknown' | 'unsupported';
}

export interface StorageItemDto {
  id: string;
  name: string;
  remotePath: string;
  isDirectory: boolean;
  sizeBytes: number | null;
  modifiedAt: string | null;
}

export interface DirectoryListingDto {
  accountId: string;
  remotePath: string;
  items: StorageItemDto[];
}

export interface TorrentPrivacyModes {
  requireEncryption: boolean;
  anonymousMode: boolean;
}

export type DownloadSource =
  | { kind: 'storageFolder'; path: string }
  | { kind: 'website'; url: string };

export interface DownloadJobDto {
  id: string;
  name: string;
  source?: DownloadSource | null;
  accountId: string;
  accountDisplayName: string;
  engineKind: string;
  direction: 'download' | 'upload';
  isUpload: boolean;
  uploadNeedsReconnect: boolean;
  isDirectory: boolean;
  destinationPath: string;
  destinationVolumeLabel?: string | null;
  status: string;
  downloadedBytes: number;
  totalBytes: number | null;
  speedBytesPerSec: number | null;
  etaSeconds: number | null;
  errorMessage: string | null;
  createdAt: string;
  finishedAt: string | null;
  destinationExists: boolean;
  canRetry: boolean;
  canRedownload: boolean;
  canPause: boolean;
  canResume: boolean;
  canCancel: boolean;
  canReplaceLink?: boolean;
  providerLabel: string | null;
  torrentPeers: number | null;
  torrentSeeders: number | null;
  torrentPrivacy: TorrentPrivacyModes | null;
  uploadSpeedBytesPerSec: number | null;
  shareRatio: number | null;
  isSeeding: boolean;
  canStopSeeding: boolean;
  thumbnailUrl: string | null;
  archiveExtractedFiles?: number | null;
  archiveTotalFiles?: number | null;
  archiveUncompressedWritten?: number | null;
  archiveUncompressedTotal?: number | null;
  archiveCurrentEntry?: string | null;
  archiveEntryPaths?: string[] | null;
}

export interface ArchiveExtractRequest {
  sessionId: string;
  selectedIds: string[];
  destinationDir: string;
  allowOverwrite: boolean;
  accountId: string;
  remoteName: string;
  providerId: string;
  archivePath: string;
  archiveParentPath: string;
}

export interface DownloadEventDto {
  kind: string;
  jobId?: string;
  job?: DownloadJobDto;
}

export interface OAuthPendingResultDto {
  sessionId: string;
  provider: string;
  suggestedDisplayName: string;
  driveInfoSummary: string | null;
}

export type ThemePreference = 'system' | 'light' | 'dark';
export type Language = LanguageSetting;
export type OverwriteBehavior = 'ask' | 'skip' | 'replace';
export type CloseBehavior = 'ask' | 'minimizeToTray' | 'quit';

export interface TorrentSettings extends TorrentPrivacyModes {
  maxConcurrentTorrents: number;
  maxDownloadLimitKbps: number;
  maxUploadLimitKbps: number;
  seedAfterDownload: boolean;
  seedRatioLimit: number;
  seedTimeMinutes: number;
  trackersOnly: boolean;
  enableIpv6Dht: boolean;
  listenPort: number;
  dhtListenPort: number;
}

export const DEFAULT_TORRENT_SETTINGS: TorrentSettings = {
  maxConcurrentTorrents: 2,
  maxDownloadLimitKbps: 0,
  maxUploadLimitKbps: 0,
  seedAfterDownload: true,
  seedRatioLimit: 1.0,
  seedTimeMinutes: 60,
  requireEncryption: true,
  anonymousMode: true,
  trackersOnly: false,
  enableIpv6Dht: true,
  listenPort: 0,
  dhtListenPort: 0,
};

export interface P2pConnectivitySettings {
  enableIceTcp: boolean;
  enableExtraStunServers: boolean;
  enablePortMapping: boolean;
  enableIpv6: boolean;
}

export const DEFAULT_P2P_CONNECTIVITY_SETTINGS: P2pConnectivitySettings = {
  enableIceTcp: false,
  enableExtraStunServers: false,
  enablePortMapping: false,
  enableIpv6: false,
};

export interface P2pConnectivityTestDto {
  primaryStunOk: boolean;
  primaryStunMapped: string | null;
  backupStunChecked: boolean;
  backupStunOk: boolean;
  backupStunMapped: string | null;
  routerChecked: boolean;
  routerKind: string | null;
}

export interface AppSettings {
  themePreference: ThemePreference;
  language: Language;
  defaultDownloadDir: string | null;
  maxConcurrentDownloads: number;
  overwriteBehavior: OverwriteBehavior;
  closeBehavior: CloseBehavior;
  preventSleep: boolean;
  quitAfterDownloads: boolean;
  automaticallyCheckForUpdates: boolean;
  lanReceivingEnabled: boolean;
  lanDeviceId: string | null;
  lanDeviceName: string | null;
  torrentSettings: TorrentSettings;
  p2pConnectivity: P2pConnectivitySettings;
  torrentNoticeAccepted: boolean;
  torrentAssociationPromptDismissed: boolean;
  customComponentPaths: Record<string, string>;
}

export const DEFAULT_SETTINGS: AppSettings = {
  themePreference: 'system',
  language: 'system',
  defaultDownloadDir: null,
  maxConcurrentDownloads: 3,
  overwriteBehavior: 'ask',
  closeBehavior: 'ask',
  preventSleep: false,
  quitAfterDownloads: false,
  automaticallyCheckForUpdates: true,
  lanReceivingEnabled: false,
  lanDeviceId: null,
  lanDeviceName: null,
  torrentSettings: { ...DEFAULT_TORRENT_SETTINGS },
  p2pConnectivity: { ...DEFAULT_P2P_CONNECTIVITY_SETTINGS },
  torrentNoticeAccepted: false,
  torrentAssociationPromptDismissed: false,
  customComponentPaths: {},
};

export interface EnqueueItem {
  relativePath?: string[];
  remotePath: string;
  name: string;
  isDirectory: boolean;
  sizeBytes: number | null;
}

export interface EnqueueRcloneRequest {
  accountId: string;
  destinationDir: string;
  items: EnqueueItem[];
  allowOverwrite?: boolean;
}

export interface UploadItem {
  localPath: string;
  allowOverwrite?: boolean;
}

export interface EnqueueUploadRequest {
  accountId: string;
  remoteParentPath: string;
  items: UploadItem[];
}

export type CloudProvider = 'google-drive' | 'dropbox' | 'onedrive';

export interface LanPeerInfo {
  id: string;
  name: string;
  os: string;
  address: string;
  supportsNotes?: boolean;
}

export interface LanIncomingRequestInfo {
  id: string;
  offer: {
    senderID: string;
    senderName: string;
    os: string;
    shareName: string;
    fileCount: number;
    totalBytes: number;
    preview: string[];
    isMultiFile: boolean;
    directoryCount: number;
  };
  sas: string;
  canRemember: boolean;
}

export interface LanTransferInfo {
  id: string;
  peerId: string;
  direction: string;
  status: string;
  sas: string | null;
  bytesTransferred: number;
  totalBytes: number;
  currentFile: string;
  error: string | null;
  canResume: boolean;
  phase?: string;
}

export interface LanReceivedInfo {
  id: string;
  peerName: string;
  path: string;
}

export interface LanNote {
  id: string;
  text: string;
  authorDeviceID: string;
  authorName: string;
  createdAtMs: number;
}

export interface LanSnapshot {
  deviceId: string;
  deviceName: string;
  receivingEnabled: boolean;
  browsingEnabled: boolean;
  discoveryError: string | null;
  diagnostics: string[];
  peers: LanPeerInfo[];
  incoming: LanIncomingRequestInfo[];
  transfers: LanTransferInfo[];
  lastReceived: LanReceivedInfo | null;
  hasTrustedSenders: boolean;
  notes: LanNote[];
}

export interface ShareFileDetails {
  isDirectory: boolean;
  sizeBytes: number | null;
}

export interface LanMobileSnapshot {
  qrUrl: string | null;
  peerName: string | null;
  error: string | null;
}

export interface LanFtpPhotoPreview {
  sessionId: string;
  name: string;
  dataUrl: string;
}

export interface LanFtpSettings {
  sessionId: string;
  host: string;
  port: number;
  username: string;
  password: string;
  destination: string;
}

export type MediaDownloadMode = 'video' | 'audio';
export type MediaVideoContainer = 'auto' | 'mp4' | 'mkv' | 'webm';
export type MediaAudioFormat = 'original' | 'mp3' | 'm4a' | 'flac' | 'wav';

export interface MediaExportOptions {
  mode: MediaDownloadMode;
  qualityId: string;
  videoContainer: MediaVideoContainer;
  audioFormat: MediaAudioFormat;
  mp3BitrateKbps: number;
  wavSampleRate?: number | null;
  wavChannels?: number | null;
  audioLanguage?: string | null;
  includeSubtitles: boolean;
  subtitleLanguage?: string | null;
  includeThumbnail: boolean;
  liveDurationSeconds?: number | null;
  photoIndex?: number | null;
}

export interface MediaQualityOption {
  id: string;
  label: string;
  height?: number | null;
  fps?: number | null;
  estimatedSizeBytes?: number | null;
  hasMp4Compatible: boolean;
  hasWebmCompatible: boolean;
}

export interface MediaAudioLanguage {
  code: string;
  label: string;
}

export interface MediaPlaylistItem {
  id: string;
  title: string;
  url: string;
  durationSeconds?: number | null;
  thumbnailUrl?: string | null;
  photoIndex?: number | null;
}

export interface MediaMetadata {
  platform: string;
  platformName: string;
  sourceUrl: string;
  title: string;
  author?: string | null;
  durationSeconds?: number | null;
  thumbnailUrl?: string | null;
  isLive: boolean;
  isIncompleteMetadata: boolean;
  videoQualities: MediaQualityOption[];
  availableContainers: MediaVideoContainer[];
  audioLanguages: MediaAudioLanguage[];
  hasSubtitles: boolean;
  subtitleLanguages?: string[];
  playlistItems: MediaPlaylistItem[];
  isPhotoPost?: boolean;
  photoItems?: MediaPlaylistItem[];
}

export interface TorrentFileEntry {
  index: number;
  path: string;
  sizeBytes: number;
}

export interface TorrentMetadata {
  infoHash: string;
  name: string;
  totalSizeBytes: number;
  pieceLength: number;
  isPrivate: boolean;
  files: TorrentFileEntry[];
  trackers: string[];
  comment?: string | null;
}

export interface P2pManifestFile {
  id: number;
  relativePath: string;
  sizeBytes: number;
}

export interface P2pManifest {
  rootName: string;
  isDirectory: boolean;
  totalBytes: number;
  files: P2pManifestFile[];
}

export type CloudBrowserRequiredReason =
  | 'webPage'
  | 'htmlInsteadOfFile'
  | 'confirmationRequired'
  | 'authorizationRequired'
  | 'unsupportedFolder'
  | 'unsupportedShareForm';

export type CloudLinkDisposition =
  | { kind: 'directFile' }
  | {
      kind: 'browserRequired';
      reason: CloudBrowserRequiredReason;
      pageUrl: string;
      message: string;
    }
  | { kind: 'temporaryUrlRefreshNeeded'; reason: string }
  | {
      kind: 'accessDeniedOrRemoved';
      reason: string;
      pageUrl?: string | null;
      canReplaceLink: boolean;
    }
  | { kind: 'networkUnavailable'; message: string }
  | { kind: 'policyBlocked'; message: string };

export type ResolvedAnyLinkDto =
  | {
      kind: 'directHttp';
      originalUrl: string;
      directUrl: string;
      providerId: string;
      providerName: string;
      fileName: string;
      sizeBytes: number | null;
      supportsResume: boolean;
      warning: string | null;
    }
  | {
      kind: 'cloudPublic';
      originalUrl: string;
      providerId: string;
      providerName: string;
      fileName: string;
      sizeBytes: number | null;
      isFolder: boolean;
      folderItemCount: number | null;
      supportsResume: boolean;
      warning: string | null;
    }
  | {
      kind: 'htmlPage';
      originalUrl: string;
      title: string | null;
      warning: string | null;
      browserReason?: CloudBrowserRequiredReason | null;
    }
  | {
      kind: 'linkIssue';
      originalUrl: string;
      disposition: CloudLinkDisposition;
    }
  | {
      kind: 'media';
      metadata: MediaMetadata;
      missingTools: string[];
    }
  | {
      kind: 'mediaToolMissing';
      originalUrl: string;
      platformId: string;
      platformName: string;
      missingTools: string[];
    }
  | {
      kind: 'magnet';
      infoHash: string;
      displayName: string | null;
      trackers: string[];
      rawUri: string;
      aria2Missing: boolean;
    }
  | {
      kind: 'p2pShare';
      sessionId: string;
      secret: string;
      signalingOrigin: string;
      canonicalWebUrl: string;
    };

export interface EnqueueHttpRequest {
  url: string;
  fileName: string;
  destinationDir: string;
  sizeBytes?: number | null;
  engineKind: 'publicHTTP' | 'cloudPublic' | 'aria2';
  providerLabel?: string | null;
  isFolder?: boolean;
}

export interface EnqueueMediaItem {
  url: string;
  title: string;
  thumbnailUrl?: string | null;
  platformName?: string | null;
  photoIndex?: number | null;
}

export interface EnqueueMediaRequest {
  items: EnqueueMediaItem[];
  destinationDir: string;
  options: MediaExportOptions;
}

export interface TorrentInspectionDto {
  metadata: TorrentMetadata;
  torrentPath: string;
  aria2Missing: boolean;
}

export interface EnqueueTorrentRequest {
  sourcePath: string;
  torrentMetadataPath?: string | null;
  name: string;
  totalSizeBytes?: number | null;
  selectedFileIndices?: number[] | null;
  destinationDir: string;
}

export interface CreatedTorrentShareDto {
  torrentPath: string;
  infoHash: string;
  magnetUri: string;
  name: string;
  totalSizeBytes: number;
  fileCount: number;
  jobId: string;
}

export interface P2pPreparedSendDto {
  sendId: string;
  manifest: P2pManifest;
}

export interface P2pReceiveStartedDto {
  receiveId: string;
  jobId: string;
  stagingDir: string;
}

export interface TorrentAssociationStatusDto {
  isDefault: boolean;
  currentProgId: string | null;
  registered: boolean;
  supported: boolean;
}

export interface PendingOpenTargetDto {
  kind: 'torrentFile' | 'p2pShare' | 'link' | 'spaceInvite';
  value: string;
}

export interface BrowserDownloadStartedDto {
  jobId: string;
  fileName: string;
  url: string;
}

export interface YtdlpUpdateInfoDto {
  installedVersion: string | null;
  latestVersion: string;
  updateAvailable: boolean;
}

export interface ComponentUpdateOfferDto {
  id: string;
  currentVersion: string | null;
  availableVersion: string;
  source: string;
}

export interface ComponentUpdatesCheckDto {
  checked: boolean;
  offers: ComponentUpdateOfferDto[];
  error: string | null;
}

export interface P2pResumeCheckpoint {
  sessionId: string;
  resumeTokenHex: string;
  resumeAuthKeyHex: string;
  manifest: P2pManifest;
  destinationDir: string;
  stagingDir: string;
  completedFileIds: number[];
  currentFileId: number | null;
  currentFileOffset: number;
  createdAtUnix: number;
  expiresAtUnix: number;
}

export interface P2pPauseReceiveForResumeParams {
  receiveId: string;
  sessionId: string;
  resumeTokenHex: string;
  resumeAuthKeyHex: string;
  completedFileIds: number[];
  currentFileId: number | null;
  currentFileOffset: number;
}

export function isComponentUsable(c: ComponentStatusDto): boolean {
  return c.state === 'ready' || c.state === 'warning';
}

export interface LocalDisk {
  id: string;
  mount: string;
  label: string;
  availableBytes: number | null;
}

export interface LocalDirectoryEntry {
  name: string;
  directory: boolean;
  bytes: number | null;
}

export type PreviewTargetDto =
  | {
      kind: 'cloud';
      accountId: string;
      remotePath: string;
      name: string;
      sizeBytes: number | null;
      modifiedAt: string | null;
    }
  | {
      kind: 'local';
      diskId: string;
      parts: string[];
      name: string;
      sizeBytes: number | null;
    }
  | {
      kind: 'archiveEntry';
      sessionId: string;
      entryId: string;
      name: string;
      sizeBytes: number | null;
    };

export type PreviewOpenDto =
  | {
      kind: 'loaded';
      dataBase64: string;
      format: string;
      mimeType: string;
      originalWidth: number | null;
      originalHeight: number | null;
      originalSize: number | null;
      bytesTransferred: number;
      sourceTier: string;
      pageCount: number | null;
    }
  | {
      kind: 'needsConfirmation';
      size: number | null;
      limit: number;
      isEvictedPlaceholder: boolean;
    };

export interface PreviewCacheStatsDto {
  totalBytes: number;
  entryCount: number;
  maxBytes: number;
}

export type ArchiveTargetDto =
  | {
      kind: 'cloud';
      accountId: string;
      remotePath: string;
      name: string;
      sizeBytes: number | null;
      modifiedAt: string | null;
    }
  | {
      kind: 'local';
      diskId: string;
      parts: string[];
      name: string;
      sizeBytes: number | null;
    };

export interface ArchiveEntryDto {
  id: string;
  entryIndex: number;
  path: string;
  name: string;
  parentPath: string;
  isDirectory: boolean;
  compressionMethod: number;
  methodDisplayName: string;
  compressedSize: number;
  uncompressedSize: number;
  modifiedAt: string | null;
  isEncrypted: boolean;
  isSymlink: boolean;
  isMethodSupported: boolean;
  unsupportedReason: string | null;
}

export type ArchiveOpenDto =
  | {
      kind: 'open';
      sessionId: string;
      archiveName: string;
      fileSize: number;
      isZip64: boolean;
      encoding: string;
      totalFileCount: number;
      loadedFromCache: boolean;
      rootEntries: ArchiveEntryDto[];
    }
  | {
      kind: 'unsupported';
      archiveName: string;
      size: number | null;
      reason: string;
    };

export interface ArchiveSelectionSummaryDto {
  selectedFileCount: number;
  totalFileCount: number;
  compressedBytes: number;
  uncompressedBytes: number;
  selectedFolderCount: number;
}

export interface ArchiveCacheStatsDto {
  totalBytes: number;
  itemCount: number;
  maxBytes: number;
}

export interface ReplaceLinkVerificationDto {
  sessionId: string | null;
  jobId: string;
  outcomeKind:
    | 'verifiedDirectResume'
    | 'requiresPrefixVerification'
    | 'mismatch'
    | 'rangeUnsupported'
    | 'incompatiblePartialState'
    | 'browserRequired'
    | 'policyBlocked'
    | 'networkUnavailable';
  message: string;
  resumeOffset: number | null;
  verificationWireBytes: number | null;
  prefixLength: number | null;
  pageUrl: string | null;
  candidateUrl: string;
  isAmbiguousFilename: boolean;
  suggestedFilename: string | null;
}

export interface ReplaceLinkCommitDto {
  jobId: string;
  resumeOffset: number;
  verificationWireBytes: number;
  usedSeparateRestartStaging: boolean;
  stagingFilePath: string | null;
}

export type SharedSpaceAvailability =
  | 'available'
  | 'owner_offline'
  | 'organizer_offline'
  | 'volume_disconnected'
  | 'file_moved'
  | 'version_changed'
  | 'access_denied'
  | 'unpublished';

export type SharedSpaceSortOrder = 'name' | 'size' | 'updated_at' | 'owner';

export type HostControlStatus =
  | 'available'
  | 'missing'
  | 'unmanaged_remote'
  | 'registration_uncertain'
  | 'store_unavailable'
  | 'owner_mismatch'
  | 'origin_mismatch'
  | 'invalid';

export interface SharedSpaceSummaryDto {
  spaceId: string;
  title: string;
  organizerDeviceId: string;
  mode: 'folder' | 'board';
  preferredView: 'list' | 'board';
  state: 'active' | 'paused' | 'expired' | 'closed';
  manualApproval: boolean;
  createdAtMs: number;
  expiresAtMs: number | null;
  catalogRevision: number;
  itemCount: number;
  memberCount: number;
  activeInviteUrl: string | null;
  activeInviteId: string | null;
  isLocalOrganizer: boolean;
  hostControlStatus: HostControlStatus;
}

export interface SpaceLifecycleResultDto {
  scope: 'remote' | 'local';
  serverConfirmed: boolean;
  detail: SharedSpaceDetailDto | null;
}

export interface SharedSpaceMemberDto {
  deviceId: string;
  displayName: string;
  deviceLabel: string | null;
  role: 'organizer' | 'member' | 'viewer';
  status: 'pending' | 'approved' | 'revoked' | 'left';
  isTemporaryGuest: boolean;
  lastSeenAtMs: number;
}

export interface SharedSpaceItemDto {
  itemId: string;
  spaceId: string;
  kind: 'file' | 'folder' | 'note' | 'link' | 'reference';
  authorDeviceId: string;
  ownerDisplayName: string;
  parentFolderId: string | null;
  title: string;
  noteText: string | null;
  linkUrl: string | null;
  fileDisplayName: string | null;
  fileRelativePath: string | null;
  sizeBytes: number | null;
  mimeType: string | null;
  contentVersion: string | null;
  availability: SharedSpaceAvailability;
  boardX: number | null;
  boardY: number | null;
  boardWidth: number | null;
  boardHeight: number | null;
  boardZIndex: number | null;
  revision: number;
  updatedAtMs: number;
}

export interface SharedSpaceDetailDto {
  summary: SharedSpaceSummaryDto;
  members: SharedSpaceMemberDto[];
  items: SharedSpaceItemDto[];
}

export interface SharedSpaceRelinkDto {
  outcome: 'restored' | 'different_content';
  candidateContentVersion: string | null;
  candidateSizeBytes: number | null;
}

export interface SharedSpaceInviteParsedDto {
  spaceId: string;
  inviteId: string;
  redactedUrl: string;
}

export interface SharedSpaceThumbnailDto {
  mimeType: string;
  dataUrl: string;
  width: number;
  height: number;
  byteLen: number;
  sha256Hex: string;
}
