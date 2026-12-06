const crypto = require('node:crypto');
class EnigmaAsyncApproval {
  constructor({now = Date.now} = {}) { this.now = now; }
  request(record, guest) {
    const fail = () => ({ok:false});
    if (!record || record.revoked || record.guest || record.sessionId || record.deliveryVersion !== 1 || record.approvalVersion !== 1) return fail();
    if (typeof guest !== 'string' || !guest.trim() || typeof record.owner !== 'string' || record.owner.toLowerCase() === guest.toLowerCase()) return fail();
    if (record.invitedRecipient && record.invitedRecipient !== guest) return fail();
    const expiry = Date.parse(record.expiresAt);
    if (!Number.isFinite(expiry) || expiry <= this.now()) return fail();
    const old = record.asyncApproval;
    if (old) {
      if (old.guest !== guest || old.expiresAt !== expiry) return fail();
      return {ok:true,repeated:true,approval:old};
    }
    const approval = {requestId:crypto.randomBytes(16).toString('hex'),guest,expiresAt:expiry};
    return {ok:true,repeated:false,approval};
  }
  decision(record, owner, requestId, approved) {
    const pending = record?.asyncApproval;
    if (!pending || record.revoked || record.guest || record.sessionId || record.deliveryVersion !== 1 || record.approvalVersion !== 1 || record.owner !== owner || pending.requestId !== requestId || typeof approved !== 'boolean') return {ok:false};
    if (pending.expiresAt <= this.now() || Date.parse(record.expiresAt) !== pending.expiresAt || (record.invitedRecipient && record.invitedRecipient !== pending.guest) || pending.guest === owner) return {ok:false};
    return {ok:true,approved,guest:pending.guest};
  }
}
module.exports = {EnigmaAsyncApproval};
