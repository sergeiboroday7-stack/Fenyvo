'use strict';
const crypto=require('node:crypto');
const model=require('./server_enigma_sequence_state.cjs');
function initial(){return {sequence:model.initialState(),messages:[]};}
function digest(e){return crypto.createHash('sha256').update(JSON.stringify([e.messageId,e.time,e.cipherType,e.ciphertext])).digest('hex');}
function validEnvelope(e){return e && typeof e.messageId==='string' && /^[a-zA-Z0-9_-]{6,120}$/.test(e.messageId) && typeof e.time==='string' && e.time.length<=64 && Number.isFinite(Date.parse(e.time)) && [2,3].includes(e.cipherType) && typeof e.ciphertext==='string' && e.ciphertext.length<=1048576 && /^[A-Za-z0-9+/]+={0,2}$/.test(e.ciphertext);}
function valid(s){
  if(!s || !model.validState(s.sequence) || !Array.isArray(s.messages) || s.messages.length>32 || Buffer.byteLength(JSON.stringify(s.messages))>8388608)return false;
  const pending=s.sequence.rows.filter(r=>!r.receiverConfirmed);
  return pending.length===s.messages.length && pending.every((r,i)=>s.messages[i].sequence===r.sequence && validEnvelope(s.messages[i].envelope) && digest(s.messages[i].envelope)===r.digest);
}
function enqueue(s,n,e){
  if(!valid(s)||!validEnvelope(e))throw Error('Invalid delivery');
  const clean={messageId:e.messageId,time:e.time,cipherType:e.cipherType,ciphertext:e.ciphertext};
  const r=model.accept(s.sequence,n,digest(clean));
  if(r.status!=='accepted')return {status:r.status,state:s};
  const next={sequence:r.state,messages:[...s.messages,{sequence:n,envelope:clean}]};
  if(!valid(next))throw Error('Queue capacity exceeded');
  return {status:r.status,state:next};
}
function confirm(s,n,side){
  if(!valid(s))throw Error('Invalid delivery state');
  if(side==='receiver' && n>s.sequence.retiredThrough){
    const row=s.sequence.rows.find(r=>r.sequence===n);
    if(row && !row.receiverConfirmed && s.messages[0]?.sequence!==n)throw Error('Out of order receipt');
  }
  const sequence=model.confirm(s.sequence,n,side);
  const next={sequence,messages:s.messages.filter(m=>sequence.rows.some(r=>r.sequence===m.sequence&&!r.receiverConfirmed))};
  if(!valid(next))throw Error('Invalid confirmation state');
  return next;
}
module.exports={initial,valid,enqueue,confirm};
