'use strict';

function createTransferContactNotifier(options) {
  const { getContacts, getActiveSocket, canReadHistory, send } = options;

  for (const fn of [getContacts, getActiveSocket, canReadHistory, send]) {
    if (typeof fn !== 'function') {
      throw new TypeError('Invalid notifier dependency');
    }
  }

  function notifyPublishedTransition(username) {
    if (typeof username !== 'string' || !username.trim()) {
      throw new TypeError('Invalid username');
    }

    const contacts = getContacts(username);
    if (!Array.isArray(contacts)) {
      throw new TypeError('Invalid contact collection');
    }

    const seen = new Set();
    let sent = 0;

    for (const contact of contacts) {
      if (typeof contact !== 'string' || !contact.trim()) continue;

      const key = contact.trim().toLowerCase();
      if (key === username.toLowerCase() || seen.has(key)) continue;
      seen.add(key);

      if (!canReadHistory(contact, username)) continue;

      const socket = getActiveSocket(contact);
      if (!socket) continue;

      send(socket, 'device_transfer_check_v2', {
        username
      });
      sent++;
    }

    return { sent };
  }

  return { notifyPublishedTransition };
}

module.exports = { createTransferContactNotifier };
