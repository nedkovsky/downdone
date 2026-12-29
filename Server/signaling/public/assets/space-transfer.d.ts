export function createTransferGuest(options: {
  spaceId: string; selfId: string; organizerId: string; organizerPublicKeyB64: string;
  iceServers: RTCIceServer[]; sign(bytes: Uint8Array): Promise<string>;
  send(frame: Record<string, unknown>): boolean | void;
  status(id: string): {isOriginalVerified: boolean; contentVersion: string} | null | undefined;
  owner(id: string): string | null | undefined;
  createPeer?: (config: RTCConfiguration) => RTCPeerConnection;
}): {
  configure(catalog: unknown): void; reconcile(): void; receive(frame: unknown): boolean;
  requestTransfer(itemId: string): string | null; cancelTransfer(id: string): boolean;
  activeTransferGrants(): Readonly<Record<string, string>>[]; readyTransferIds(): string[];
  close(): void;
};
