export function createTransferGuest(options: {
  spaceId: string; selfId: string; organizerId: string; organizerPublicKeyB64: string;
  iceServers: RTCIceServer[]; sign(bytes: Uint8Array, grant: Readonly<Record<string, string>>): Promise<string>;
  redeem?(grant: Readonly<Record<string, string>>, peerDeviceId: string): Promise<void>;
  readChunk?(grant: Readonly<Record<string, string>>, peerDeviceId: string, offset: number): Promise<Chunk>;
  metadata?(id: string): Metadata | undefined;
  onActivity?(active: boolean): void;
  onDownload?(snapshot: DownloadSnapshot): void;
  send(frame: Record<string, unknown>): boolean | void;
  status(id: string): {isOriginalVerified: boolean; contentVersion: string} | null | undefined;
  owner(id: string): string | null | undefined;
  createPeer?: (config: RTCConfiguration) => RTCPeerConnection;
}): DownloadAPI & {
  configure(catalog: unknown): void; reconcile(): void; receive(frame: unknown): boolean;
  requestTransfer(itemId: string): string | null; cancelTransfer(id: string): boolean;
  activeTransferGrants(): Readonly<Record<string, string>>[]; readyTransferIds(): string[];
  close(): void;
};
export type Metadata = { size: number; sha256?: string };
export type Chunk = { data: string } | { sha256: string };
export type DownloadSnapshot = Readonly<{
  id: string; itemId: string; bytes: number; total: number; speed: number;
  sha256?: string; error?: string; state: 'connecting' | 'receiving' | 'paused' | 'cancelled' | 'failed' | 'completed';
}>;
export interface DownloadAPI {
  downloadFile(itemId: string, info?: Metadata, sink?: WritableStreamDefaultWriter<Uint8Array>): Promise<string | null>;
  fileDownloads(): DownloadSnapshot[];
  downloadResult(id: string): Blob | undefined;
  pauseDownload(id: string): boolean;
  resumeDownload(id: string): Promise<boolean>;
  cancelDownload(id: string): boolean;
  forgetDownload(id: string): boolean;
}
export function createFileDownloads(options: {
  status(id: string): {isOriginalVerified: boolean; contentVersion: string} | null | undefined;
  metadata?(id: string): Metadata | undefined;
  existing?(id: string): ((offset: number) => void) | undefined;
  request(id: string): string | null | Promise<string | null>;
  cancel(id: string): void;
  onChange?(snapshot: DownloadSnapshot): void;
}): {
  api: DownloadAPI;
  receive(id: string, parts: string[]): Promise<void>;
  disconnect(id: string, reason?: string): void;
  ready(id: string, send: (offset: number) => void): void;
  close(): void;
};
