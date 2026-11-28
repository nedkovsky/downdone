export interface CommandError { code: string; message: string; retryAfterSeconds: number | null }
export interface ComponentDownloadProgressDto { id: string; stage: string; downloadedBytes: number; totalBytes: number | null; message: string | null }
export interface ComponentStatusDto { id: string; displayName: string; state: string; source: string; version: string | null; path: string | null; architecture: string | null; integrity: string; message: string | null; hasCustomPath: boolean }
export interface AccountDto { id: string; displayName: string; provider: string; remoteName: string; source: string; isDeletable: boolean; status: string; errorMessage: string | null; backoffRemainingSeconds: number | null; needsReconnect: boolean }
export interface StorageItemDto { id: string; name: string; remotePath: string; isDirectory: boolean; sizeBytes: number | null; modifiedAt: string | null }
export interface DirectoryListingDto { accountId: string; remotePath: string; items: StorageItemDto[] }
export interface DownloadJobDto { id: string; name: string; remotePath: string; accountId: string; accountDisplayName: string; engineKind: string; isDirectory: boolean; destinationPath: string; status: string; downloadedBytes: number; totalBytes: number | null; speedBytesPerSec: number | null; etaSeconds: number | null; errorMessage: string | null; createdAt: string; finishedAt: string | null; destinationExists: boolean; canRetry: boolean; canRedownload: boolean; canPause: boolean; canResume: boolean; canCancel: boolean }
export interface DownloadEventDto { kind: string; jobId?: string; job?: DownloadJobDto }
export interface OAuthPendingResultDto { sessionId: string; provider: string; suggestedDisplayName: string; driveInfoSummary: string | null }
export type ThemePreference = 'system' | 'light' | 'dark';
export type Language = 'system' | 'en' | 'ru';
export type OverwriteBehavior = 'ask' | 'skip' | 'replace';
export interface AppSettings { themePreference: ThemePreference; language: Language; defaultDownloadDir: string | null; maxConcurrentDownloads: number; overwriteBehavior: OverwriteBehavior; preventSleep: boolean; customComponentPaths: Record<string, string> }
export interface EnqueueItem { remotePath: string; name: string; isDirectory: boolean; sizeBytes: number | null }
export interface EnqueueRcloneRequest { accountId: string; destinationDir: string; items: EnqueueItem[]; allowOverwrite?: boolean }
export type CloudProvider = 'google-drive' | 'dropbox' | 'onedrive';
