const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '..', 'server.js'), 'utf8');
const start = source.indexOf('if (type === ' + String.fromCharCode(39) + 'enigma_direct_invite_decline' + String.fromCharCode(39) + ') {');
const end = source.indexOf('if (type === ' + String.fromCharCode(39) + 'temporary_contact_create' + String.fromCharCode(39) + ') {', start);
assert.ok(start >= 0 && end > start, 'decline route missing');
const route = source.slice(start, end);
test('decline requires authenticated matching socket', () => {
  assert.match(route, /currentUser\s*&&\s*onlineUsers\.get\(currentUser\)\s*===\s*ws/);
});
test('decline checks token and bound recipient', () => {
  assert.match(route, /a-f0-9/);
  assert.match(route, /record\.invitedRecipient/);
  assert.match(route, /recipient\.toLowerCase\(\)/);
});
test('decline revokes durably with rollback', () => {
  assert.match(route, /record\.revoked\s*=\s*true/);
  assert.match(route, /saveJsonObjectFile\(TEMPORARY_CONTACTS_FILE/);
  assert.match(route, /catch\s*\(error\)/);
  assert.match(route, /record\.revoked\s*=\s*false/);
});
test('decline ACK does not expose sender identity', () => {
  const ack = route.match(/send\(ws,\s*'enigma_direct_invite_decline_status',[\s\S]*?\);/);
  assert.ok(ack);
  assert.doesNotMatch(ack[0], /\b(sender|owner|from|username|avatar)\s*:/);
  assert.match(ack[0], /processed:\s*true/);
});
