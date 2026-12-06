'use strict';
const INVITE_MINUTES = [60,1440,10080,43200];
const CHAT_MINUTES = [15,60,1440,43200];
function validInviteDuration(value) { return INVITE_MINUTES.includes(value); }
function validChatDuration(value) { return value === null || CHAT_MINUTES.includes(value); }
function startLifetime(minutes,now=Date.now()) {
  if (!validChatDuration(minutes) || !Number.isSafeInteger(now) || now < 0) throw Error('Invalid lifetime');
  const joinedAt = new Date(now).toISOString();
  return {joinedAt,unlimited:minutes === null,expiresAt:minutes === null ? null : new Date(now+minutes*60000).toISOString()};
}
function isLiveSession(record,now=Date.now()) {
  if (!record || record.revoked === true || !record.owner || !record.guest || record.owner === record.guest || !/^[a-f0-9]{48}$/.test(record.sessionId || '')) return false;
  if (record.unlimited === true) return record.asyncVersion === 1 && record.deliveryVersion === 1 && record.approvalVersion === 1 && record.chatDurationMinutes === null && record.expiresAt === null && Number.isFinite(Date.parse(record.joinedAt)) && Date.parse(record.joinedAt) <= now;
  if (record.unlimited !== undefined && record.unlimited !== false) return false;
  const expiry = Date.parse(record.expiresAt || '');
  return Number.isFinite(expiry) && expiry > now;
}
module.exports = {validInviteDuration,validChatDuration,startLifetime,isLiveSession};
