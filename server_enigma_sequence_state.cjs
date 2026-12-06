'use strict';
const {classifySequence,canRetire}=require('./server_enigma_sequence.cjs');
function initialState(){return {acceptedThrough:0,retiredThrough:0,rows:[]};}
function validState(s){
  if(!s || !Number.isSafeInteger(s.acceptedThrough) || !Number.isSafeInteger(s.retiredThrough) || s.retiredThrough<0 || s.acceptedThrough<s.retiredThrough || !Array.isArray(s.rows) || s.rows.length>64 || s.rows.length!==s.acceptedThrough-s.retiredThrough) return false;
  return s.rows.every((r,i)=>r && r.sequence===s.retiredThrough+i+1 && /^[a-f0-9]{64}$/.test(r.digest || '') && typeof r.senderConfirmed==='boolean' && typeof r.receiverConfirmed==='boolean');
}
function accept(s,sequence,digest){
  if(!validState(s) || typeof digest!=='string' || !/^[a-f0-9]{64}$/.test(digest)) throw Error('Invalid sequence state');
  const kind=classifySequence(sequence,s.retiredThrough,s.acceptedThrough);
  if(kind==='retired') return {status:'retired',state:s};
  if(kind==='existing'){const row=s.rows.find(r=>r.sequence===sequence);if(row.digest!==digest) throw Error('Sequence conflict');return {status:'existing',state:s};}
  if(kind!=='next' || s.rows.length>=64) throw Error('Sequence unavailable');
  return {status:'accepted',state:{...s,acceptedThrough:sequence,rows:[...s.rows,{sequence,digest,senderConfirmed:false,receiverConfirmed:false}]}};
}
function confirm(s,sequence,side){
  if(!validState(s) || !Number.isSafeInteger(sequence) || sequence<=0 || !['sender','receiver'].includes(side)) throw Error('Invalid confirmation');
  if(sequence<=s.retiredThrough)return s;
  if(sequence>s.acceptedThrough)throw Error('Unknown sequence');
  const field=side==='sender'?'senderConfirmed':'receiverConfirmed';
  const rows=s.rows.map(r=>r.sequence===sequence?{...r,[field]:true}:r);
  let retiredThrough=s.retiredThrough;
  while(rows.length && canRetire(rows[0].sequence,retiredThrough,s.acceptedThrough,rows[0].senderConfirmed,rows[0].receiverConfirmed)){retiredThrough=rows.shift().sequence;}
  return {...s,retiredThrough,rows};
}
module.exports={initialState,validState,accept,confirm};
