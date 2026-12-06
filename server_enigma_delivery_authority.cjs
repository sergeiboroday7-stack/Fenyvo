'use strict';
const {isLiveSession}=require('./server_enigma_lifetime.cjs');
function authorize(record,user,operation,now=Date.now()){
  if(typeof user!=='string' || !user || !record || record.deliveryProtocolVersion!==2 || record.asyncVersion!==1 || record.deliveryVersion!==1 || record.approvalVersion!==1 || record.allowMessages===false || !isLiveSession(record,now))return null;
  if(typeof record.owner!=='string' || typeof record.guest!=='string' || record.owner.toLowerCase()===record.guest.toLowerCase())return null;
  const role=user===record.owner?'owner':user===record.guest?'guest':null;
  if(!role)return null;
  const peerRole=role==='owner'?'guest':'owner';
  if(operation==='enqueue' || operation==='sender_confirm')return {sessionId:record.sessionId,role:peerRole,side:'sender'};
  if(operation==='pull' || operation==='receiver_confirm')return {sessionId:record.sessionId,role,side:'receiver'};
  return null;
}
module.exports={authorize};
