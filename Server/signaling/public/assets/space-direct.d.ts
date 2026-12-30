export type DirectGrant = Readonly<Record<string, string>>;
export type DirectSignal = {
  type: 'SPACE_TRANSFER_SIGNAL'; transfer_id: string; grant_id: string;
  kind: 'offer' | 'answer' | 'ice'; payload: string; mid?: string; signature_b64: string;
};
export function verifyGrant(grant: DirectGrant, organizerPublicKeyB64: string): Promise<void>;
export function validateDirectSignal(frame: unknown): frame is DirectSignal;
export function verifyDirectSignal(frame: DirectSignal, grant: DirectGrant, senderId: string, senderPublicKeyB64: string): Promise<void>;
export function createDirectLink(options: {
  grant: DirectGrant; selfId: string; peerPublicKeyB64: string; iceServers: RTCIceServer[];
  sign(bytes: Uint8Array): Promise<string>;
  send(frame: DirectSignal): boolean | Promise<boolean>;
  readChunk?(offset: number): Promise<{data: string} | {sha256: string}>;
  onBlock?(parts: string[]): Promise<void>;
  onReady(): void | Promise<void>; onFail(): void; createPeer?(config: RTCConfiguration): RTCPeerConnection;
}): { start(): void; pull(offset: number): void; receive(frame: DirectSignal): void; close(): void };
