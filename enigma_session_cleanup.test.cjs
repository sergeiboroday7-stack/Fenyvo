const test=require('node:test');
const assert=require('node:assert/strict');
const fs=require('node:fs');
const vm=require('node:vm');
const source=fs.readFileSync('server.js','utf8');
const start=source.indexOf('const enigmaRevocationDeliveries = new WeakMap();');
const end=source.indexOf('function processExpiredEnigmaInvites() {',start);
const ackStart=source.indexOf('if (type === '+String.fromCharCode(39)+'enigma_session_cleanup_ack_v2'+String.fromCharCode(39)+') {');
const ackEnd=source.indexOf('if (type === '+String.fromCharCode(39)+'enigma_invite_delete_ack'+String.fromCharCode(39)+') {',ackStart);
assert.ok(start>=0 && end>start && ackStart>=0 && ackEnd>ackStart);
const deliveryCode=source.slice(start,end);
const ackCode=source.slice(ackStart,ackEnd);
const id='a'.repeat(48);
const token='b'.repeat(64);
function setup() {
  const events=[];
  const owner={readyState:1,user:'owner'};
  const guest={readyState:1,user:'guest'};
  const outsider={readyState:1,user:'outsider'};
  const onlineUsers=new Map([['owner',owner],['guest',guest],['outsider',outsider]]);
  const temporaryContacts={[token]:{sessionId:id,owner:'owner',guest:'guest',revoked:true,deliveryProtocolVersion:2,deliveryVersion:1,approvalVersion:1,asyncVersion:1}};
  let fail=false;
  let saved=null;
  const ctx=vm.createContext({temporaryContacts,onlineUsers,enigmaV2Registry:{},WebSocket:{OPEN:1},enigmaPilotSocket:()=>true,wsSessionIdentity:{getAuthenticatedUser:ws=>ws.user},send:(ws,type,data)=>events.push({user:ws.user,type,data}),persistEnigmaInviteState:next=>{if(fail)throw Error('disk failure');saved=JSON.parse(JSON.stringify(next));}});
  vm.runInContext(deliveryCode,ctx);
  function ack(user,ws,sessionId=id){ctx.currentUser=user;ctx.ws=ws;ctx.type='enigma_session_cleanup_ack_v2';ctx.data={sessionId};vm.runInContext('(function(){'+ackCode+'})()',ctx);}
  return {events,owner,guest,outsider,onlineUsers,temporaryContacts,ack,deliver:()=>vm.runInContext('deliverPendingEnigmaRevocations()',ctx),fail:()=>{fail=true;},saved:()=>saved};
}
test('revoked session delivered only to its participants',()=>{const s=setup();s.deliver();assert.equal(s.events.length,2);assert.deepEqual(s.events.map(e=>e.user),['owner','guest']);});
test('offline participant receives revocation after reconnect',()=>{const s=setup();s.onlineUsers.delete('guest');s.deliver();assert.equal(s.events.length,1);s.onlineUsers.set('guest',s.guest);s.deliver();assert.equal(s.events.length,2);assert.equal(s.events[1].user,'guest');});
test('active session cannot be acknowledged or revoked by cleanup',()=>{const s=setup();s.temporaryContacts[token].revoked=false;s.deliver();s.ack('owner',s.owner);assert.equal(s.events.length,0);assert.equal(s.saved(),null);});
test('outsider and mismatched socket cannot acknowledge',()=>{const s=setup();s.ack('outsider',s.outsider);s.ack('owner',s.guest);assert.equal(s.saved(),null);assert.equal(s.events.length,0);});
test('owner and guest confirmations persist separately',()=>{const s=setup();s.ack('owner',s.owner);assert.equal(s.saved()[token].sessionCleanupAck.owner,true);assert.equal(s.saved()[token].sessionCleanupAck.guest,false);s.ack('guest',s.guest);assert.equal(s.saved()[token].sessionCleanupAck.guest,true);assert.ok(s.saved()[token].sessionCleanupCompletedAt);});
test('acknowledged participant receives no repeated revocation',()=>{const s=setup();s.ack('owner',s.owner);s.events.length=0;s.deliver();assert.equal(s.events.length,1);assert.equal(s.events[0].user,'guest');});
test('duplicate acknowledgement remains successful',()=>{const s=setup();s.ack('owner',s.owner);s.ack('owner',s.owner);assert.equal(s.events.length,2);assert.equal(s.events[1].data.success,true);});
test('failed persistence never confirms deletion',()=>{const s=setup();s.fail();s.ack('owner',s.owner);assert.equal(s.events[0].data.success,false);assert.equal(s.temporaryContacts[token].sessionCleanupAck,undefined);});
test('ambiguous session identity fails closed',()=>{const s=setup();s.temporaryContacts['c'.repeat(64)]={...s.temporaryContacts[token]};s.deliver();s.ack('owner',s.owner);assert.equal(s.events.length,0);assert.equal(s.saved(),null);});
test('wrong session identifier cannot acknowledge',()=>{const s=setup();s.ack('owner',s.owner,'d'.repeat(48));assert.equal(s.saved(),null);assert.equal(s.events.length,0);});