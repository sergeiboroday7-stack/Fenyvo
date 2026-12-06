'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const path = require('node:path');
const {resolveExactNickname} = require('./server_enigma_nickname_lookup');
const source = fs.readFileSync(path.join(__dirname,'server.js'),'utf8');
const start = source.indexOf('if (type === ' + String.fromCharCode(39) + 'enigma_nickname_lookup' + String.fromCharCode(39) + ') {');
const end = source.indexOf('if (type === ' + String.fromCharCode(39) + 'enigma_direct_invite' + String.fromCharCode(39) + ') {',start);
assert.ok(start >= 0 && end > start);
const handler = new vm.Script('(function(){'+source.slice(start,end)+'})()');
function run(options={}) {
  const ws={}; const sent=[]; let reads=0;
  const users={Alice:{},Bob:{},Charlie:{}};
  const currentUser=options.unauthenticated ? null : 'Alice';
  const buffer=Buffer.from([255,216,255,217]);
  const context={type:'enigma_nickname_lookup',currentUser,ws,registeredUsers:users,
    onlineUsers:new Map([['Alice',options.wrongSocket?{}:ws]]),
    wsSessionIdentity:{getAuthenticatedUser:()=>options.wrongIdentity?'Charlie':'Alice'},
    data:{requestId:'test123',nickname:options.nickname||'Bob'},
    enigmaNicknameLookupLastAttempt:new WeakMap(),resolveExactNickname,
    isBlockedBy:(a,b)=>options.blocked===a,
    getAcceptedCommunicationContacts:u=>options.noContact?[]:options.oneWay&&u==='Bob'?[]:u==='Alice'?['Bob']:u==='Bob'?['Alice']:[],
    AVATARS_DIR:path.resolve('fake_avatars'),path,
    getAvatarPath:u=>path.resolve('fake_avatars',options.outside?'../outside.jpg':u+'.jpg'),
    fs:{lstatSync:()=>{if(options.missing)throw Error('missing');return {isFile:()=>!options.symlink,size:options.oversize?524289:buffer.length};},readFileSync:()=>{reads++;return buffer;}},
    send:(socket,type,data)=>sent.push({type,data})};
  handler.runInNewContext(context); return {result:sent[0]?.data,reads};
}
test('mutual contacts receive avatar',()=>{const r=run();assert.equal(r.result.avatar,'/9j/2Q==');assert.equal(r.reads,1);});
test('unknown user keeps search but no avatar',()=>{const r=run({noContact:true});assert.equal(r.result.found,true);assert.equal(r.result.avatar,undefined);assert.equal(r.reads,0);});
test('one-way contact denied',()=>{assert.equal(run({oneWay:true}).reads,0);});
test('recipient block denied',()=>{assert.equal(run({blocked:'Bob'}).reads,0);});
test('sender block denied',()=>{assert.equal(run({blocked:'Alice'}).reads,0);});
test('missing avatar is safe',()=>{const r=run({missing:true});assert.equal(r.result.found,true);assert.equal(r.result.avatar,undefined);});
test('oversize avatar rejected',()=>{assert.equal(run({oversize:true}).reads,0);});
test('symlink rejected',()=>{assert.equal(run({symlink:true}).reads,0);});
test('outside avatar directory rejected',()=>{assert.equal(run({outside:true}).reads,0);});
test('unauthenticated request rejected',()=>{assert.equal(run({unauthenticated:true}).result,undefined);});
test('wrong socket rejected',()=>{assert.equal(run({wrongSocket:true}).result,undefined);});
test('wrong authenticated identity rejected',()=>{assert.equal(run({wrongIdentity:true}).result,undefined);});
test('self lookup rejected',()=>{assert.equal(run({nickname:'Alice'}).result.found,false);});
test('missing nickname rejected',()=>{assert.equal(run({nickname:'Nobody'}).result.found,false);});
