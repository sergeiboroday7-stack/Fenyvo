'use strict';
function createSignalSignatureVerifier(signal) {
  if (!signal || !signal.PublicKey || typeof signal.PublicKey.deserialize !== 'function') throw Error('Signal verifier unavailable');
  function decode(value, expected) {
    if (typeof value !== 'string') throw Error('Invalid base64 input');
    const bytes = Buffer.from(value, 'base64');
    if (bytes.length !== expected || bytes.toString('base64') !== value) throw Error('Invalid base64 encoding');
    return bytes;
  }
  function verify(publicKeyBase64, messageBytes, signatureBase64) {
    try {
      const pub = decode(publicKeyBase64, 33);
      if (pub[0] !== 5 || !Buffer.isBuffer(messageBytes) || messageBytes.length === 0) return false;
      const sig = decode(signatureBase64, 64);
      const key = signal.PublicKey.deserialize(pub);
      return key.verify(messageBytes, sig) === true;
    } catch (_) { return false; }
  }
  return Object.freeze({verify});
}
module.exports = {createSignalSignatureVerifier};
