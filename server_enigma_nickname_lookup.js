'use strict';
function resolveExactNickname(users, input, self) {
  const query = String(input || '').trim();
  if (!query || query.length > 128 || /[\u0000-\u001f]/.test(query)) return null;
  const sender = String(self || '').trim().toLowerCase();
  if (query.toLowerCase() === sender) return null;
  const matches = Object.keys(users || {}).filter(name => name.toLowerCase() === query.toLowerCase());
  return matches.length === 1 ? matches[0] : null;
}
module.exports = {resolveExactNickname};
