'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {validateDirectInvite} = require('../server_enigma_direct_invite');
const token = 'a'.repeat(64);
const users = {Alice:{},Bob:{},Charlie:{}};
const now = Date.parse('2026-11-29T00:00:00Z');
const base = {owner:'Bob',approvalVersion:1,expiresAt:'2026-12-01T00:00:00Z',revoked:false,invitedRecipient:'Alice'};
function check(changes={},sender='Bob',recipient='alice') {
  return validateDirectInvite({sender,recipient,token,users,contacts:{[token]:{...base,...changes}},now}).ok;
}
test('same token and recipient may be verified again',()=>assert.equal(check(),true));
test('different recipient cannot reuse a bound token',()=>assert.equal(check({},'Bob','Charlie'),false));
test('different sender cannot reuse a token',()=>assert.equal(check({},'Charlie'),false));
test('revoked token cannot be replayed',()=>assert.equal(check({revoked:true}),false));
test('expired token cannot be replayed',()=>assert.equal(check({expiresAt:'2026-11-28T00:00:00Z'}),false));
test('guest token cannot be replayed',()=>assert.equal(check({guest:'Charlie'}),false));
test('server replay branch precedes rate limit and notification',()=>{
  const s=fs.readFileSync(path.join(__dirname,'..','server.js'),'utf8');
  const start=s.indexOf('if (type === \'enigma_direct_invite\') {');
  const end=s.indexOf('if (type === \'enigma_direct_invite_pending_get\') {',start);
  assert.ok(start>=0 && end>start);
  const route=s.slice(start,end);
  const replay=route.indexOf('if (replayRecord && replayRecord.invitedRecipient)');
  const limit=route.indexOf('const previous = enigmaDirectInviteLastAttempt');
  const notify=route.indexOf('enigma_direct_invite_received');
  assert.ok(replay>=0 && replay<limit && limit<notify);
  assert.match(route,/replayed: true/);
  assert.match(route,/replayed: true[\s\S]*?return;/);
});
