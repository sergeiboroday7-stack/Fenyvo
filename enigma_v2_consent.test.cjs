const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {EnigmaAsyncApproval} = require('./server_enigma_async_approval.cjs');
const now = Date.now();
const service = new EnigmaAsyncApproval({now:()=>now});
function record(){return {owner:'alice',deliveryVersion:1,deliveryProtocolVersion:2,approvalVersion:1,expiresAt:new Date(now+60000).toISOString(),invitedRecipient:'bob'};}
function pending(){const r=record();r.asyncApproval=service.request(r,'bob').approval;return r;}
test('valid guest request',()=>{const a=service.request(record(),'bob');assert.equal(a.ok,true);assert.match(a.approval.requestId,/^[a-f0-9]{32}$/);});
test('outsider cannot join directed invite',()=>assert.equal(service.request(record(),'eve').ok,false));
test('owner cannot join own invite',()=>assert.equal(service.request(record(),'alice').ok,false));
test('repeat preserves request identity',()=>{const r=pending();const a=service.request(r,'bob');assert.equal(a.repeated,true);assert.equal(a.approval.requestId,r.asyncApproval.requestId);});
test('owner approves persisted request after restart',()=>{const r=JSON.parse(JSON.stringify(pending()));const restarted=new EnigmaAsyncApproval({now:()=>now});assert.deepEqual(restarted.decision(r,'alice',r.asyncApproval.requestId,true),{ok:true,approved:true,guest:'bob'});});
test('outsider cannot approve',()=>{const r=pending();assert.equal(service.decision(r,'eve',r.asyncApproval.requestId,true).ok,false);});
test('wrong request cannot approve',()=>{const r=pending();assert.equal(service.decision(r,'alice','0'.repeat(32),true).ok,false);});
test('denial is distinct from approval',()=>{const r=pending();assert.equal(service.decision(r,'alice',r.asyncApproval.requestId,false).approved,false);});
test('expired request rejected',()=>{const r=pending();const later=new EnigmaAsyncApproval({now:()=>now+60001});assert.equal(later.decision(r,'alice',r.asyncApproval.requestId,true).ok,false);});
test('revoked request rejected',()=>{const r=pending();r.revoked=true;assert.equal(service.decision(r,'alice',r.asyncApproval.requestId,true).ok,false);});
test('established session cannot be approved again',()=>{const r=pending();r.guest='bob';r.sessionId='a'.repeat(48);assert.equal(service.decision(r,'alice',r.asyncApproval.requestId,true).ok,false);assert.equal(service.request(r,'bob').ok,false);});
test('server consent binding wiring',()=>{const s=fs.readFileSync(path.join(__dirname,'server.js'),'utf8');assert.ok(s.includes('nextRecord.approvedRequestId = requestId'));assert.ok(s.includes('consentId:requestId'));assert.ok(s.includes('consentId:token'));assert.ok(s.includes('record.approvedRequestId : inviteToken'));assert.ok(s.includes('consentId,approvedAt:record.joinedAt'));});