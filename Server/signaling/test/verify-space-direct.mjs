import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { verifyGrant, validateDirectSignal, verifyDirectSignal } from '../public/assets/space-direct.js';
import { createTransferGuest } from '../public/assets/space-transfer.js';

const fixture = JSON.parse(readFileSync(new URL('../../../fixtures/stage7/space-fixtures.json', import.meta.url)));
const grant = { ...fixture.transfer_grant };
for (const k of ['issued_at_ms', 'expires_at_ms', 'access_generation']) grant[k] = String(grant[k]);
await verifyGrant(grant, fixture.organizer_public_key_b64);
for (const change of [{ item_id: 'other' }, { access_generation: '02' }, { local_path: 'private' },
  { access_generation: '18446744073709551616' }, { expires_at_ms: grant.issued_at_ms }]) {
  await assert.rejects(verifyGrant({ ...grant, ...change }, fixture.organizer_public_key_b64));
}
const frame = { type: 'SPACE_TRANSFER_SIGNAL', transfer_id: grant.transfer_id, grant_id: grant.grant_id,
  kind: 'ice', payload: 'candidate:1 1 UDP 10 127.0.0.1 12345 typ host', signature_b64: grant.signature_b64 };
assert.ok(validateDirectSignal(frame));
for (const change of [{payload: frame.payload + ' typ relay'}, {payload: 'x'.repeat(32769)}, {path: '/private'}]) {
  assert.equal(validateDirectSignal({...frame, ...change}), false);
}
await assert.rejects(verifyDirectSignal(frame, grant, grant.owner_device_id, fixture.organizer_public_key_b64));
const sent = [];
let verified = true;
const guest = createTransferGuest({ spaceId: 's', selfId: 'r', organizerId: 'a',
  organizerPublicKeyB64: fixture.organizer_public_key_b64, owner: () => 'b',
  status: () => ({ isOriginalVerified: verified, contentVersion: 'v1' }), send: f => sent.push(f) });
const catalog = { space_id: 's', catalog_version: 2, file_status_version: 1, transfer_control_version: 1, access_generation: '1' };
guest.configure(catalog);
assert.equal(guest.requestTransfer('item'), null);
guest.configure({...catalog, direct_link_version: 1});
guest.configure({...catalog, direct_link_version: 1});
assert.equal(sent.length, 2);
const id = guest.requestTransfer('item');
assert.ok(id);
assert.equal(guest.requestTransfer('item'), id);
verified = false;
guest.reconcile();
assert.equal(sent.at(-1).type, 'SPACE_TRANSFER_CANCEL');
assert.equal(guest.cancelTransfer(id), false);
guest.close();
console.log('PASS direct grant, ICE bounds, subscriptions, cancellation');
