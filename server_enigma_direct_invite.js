'use strict';
function validateDirectInvite({sender, recipient, token, users, contacts, now = Date.now()}) {
  const fail = () => ({ok: false, code: 'unavailable'});
  const from = String(sender || '').trim();
  const to = String(recipient || '').trim();
  const key = String(token || '').trim();
  if (!from || !to || from.toLowerCase() === to.toLowerCase()) return fail();
  if (to.length > 128 || /[\u0000-\u001f]/.test(to)) return fail();
  if (!/^[a-f0-9]{64}$/.test(key)) return fail();
  const matchingRecipients = Object.keys(users || {}).filter(name => name.toLowerCase() === to.toLowerCase());
  if (matchingRecipients.length !== 1) return fail();
  const canonicalRecipient = matchingRecipients[0];
  const record = contacts && contacts[key];
  if (!record || record.revoked === true || record.approvalVersion !== 1) return fail();
  if (String(record.owner || '').toLowerCase() !== from.toLowerCase()) return fail();
  if (record.guest || (record.invitedRecipient && record.invitedRecipient !== canonicalRecipient)) return fail();
  const expires = Date.parse(record.expiresAt || '');
  if (!Number.isFinite(expires) || expires <= now) return fail();
  return {ok: true, recipient: canonicalRecipient};
}
module.exports = {validateDirectInvite};
