'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname, '..', 'server.js'), 'utf8');
function section(start, end) { const a = source.indexOf(start); assert.ok(a >= 0, 'start anchor missing'); const b = source.indexOf(end, a + start.length); assert.ok(b > a, 'end anchor missing'); return source.slice(a, b); }
const direct = section('if (type === ' + String.fromCharCode(39) + 'enigma_direct_invite' + String.fromCharCode(39) + ') {', 'if (type === ' + String.fromCharCode(39) + 'temporary_contact_create' + String.fromCharCode(39) + ') {');
const resolve = section('if (type === ' + String.fromCharCode(39) + 'temporary_contact_resolve' + String.fromCharCode(39) + ') {', 'if (type === ' + String.fromCharCode(39) + 'temporary_contact_pending_get' + String.fromCharCode(39) + ') {');
const join = section('if (type === ' + String.fromCharCode(39) + 'temporary_contact_join' + String.fromCharCode(39) + ') {', 'if (type === ' + String.fromCharCode(39) + 'temporary_message' + String.fromCharCode(39) + ') {');
test('direct invite uses authenticated socket and validates token', () => { assert.match(direct, /onlineUsers\.get\(currentUser\) === ws/); assert.match(direct, /validateDirectInvite\(/); assert.match(direct, /record\.invitedRecipient = verdict\.recipient/); });
test('recipient notification excludes sender identity fields', () => {const e = direct.match(/send\(recipientSocket,[\s\S]*?\}\);/); assert.ok(e); assert.match(e[0], /enigma_direct_invite_received/); assert.doesNotMatch(e[0], /\b(sender|owner|from|username|avatar)\s*:/); });
test('resolve is bound to invited recipient', () => {assert.match(resolve, /record\.invitedRecipient/); assert.match(resolve, /currentUser\.toLowerCase\(\)/); assert.ok(resolve.indexOf('record.invitedRecipient') < resolve.indexOf('success: true'));});
test('join is bound to invited recipient', () => {assert.match(join, /record\.invitedRecipient/); assert.match(join, /String\(currentUser\)\.toLowerCase\(\)/); assert.ok(join.indexOf('record.invitedRecipient') < join.indexOf('let sessionId'));});
test('route enforces request cooldown', () => {assert.match(direct, /now - previous >= 60000/);});
