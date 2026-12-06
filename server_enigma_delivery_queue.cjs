'use strict';
const fs = require('node:fs');
const crypto = require('node:crypto');

// Only ciphertext. Callers MUST authenticate and authorize live session/role
// before enqueue, list or ack. No user identifiers are stored here.
class EnigmaDeliveryQueue {
  constructor(file, { now = Date.now, maxEntries = 256, maxBytes = 8*1024*1024, maxPerSession = 32, maxReceipts = 16384, maxReceiptBytes = 8*1024*1024 } = {}) {
    this.file = file; this.now = now; this.maxEntries = maxEntries;
    this.maxBytes = maxBytes; this.maxPerSession = maxPerSession;
    this.maxReceipts = maxReceipts; this.maxReceiptBytes = maxReceiptBytes;
    this.rows = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : [];
    if (!Array.isArray(this.rows) || this.rows.some(r => !this.valid(r))) throw Error('Invalid ENIGMA queue');
    this.checkCapacity(this.rows);
    this.prune();
  }
  valid(r) {
    return r && /^[a-f0-9]{48}$/.test(r.sessionId) && ['owner','guest'].includes(r.role) && /^[a-zA-Z0-9_-]{6,120}$/.test(r.messageId) && Number.isSafeInteger(r.expiresAt) && typeof r.time === 'string' && r.time.length <= 64 && Number.isFinite(Date.parse(r.time)) && typeof r.digest === 'string' && /^[a-f0-9]{64}$/.test(r.digest) && (r.acked === true ? r.ciphertext === undefined : r.acked === false && [2,3].includes(r.cipherType) && typeof r.ciphertext === 'string' && r.ciphertext.length <= 1024*1024 && /^[A-Za-z0-9+/]+={0,2}$/.test(r.ciphertext));
  }
  // Reserve receipt space at enqueue time: ACK must not require new capacity.
  checkCapacity(rows) {
    const pending = rows.filter(r => !r.acked);
    const receipts = rows.map(({ciphertext,cipherType,...rest}) => ({...rest,acked:true}));
    if (pending.length > this.maxEntries || Buffer.byteLength(JSON.stringify(pending)) > this.maxBytes)
      throw Error('ENIGMA queue full');
    if (receipts.length > this.maxReceipts || Buffer.byteLength(JSON.stringify(receipts)) > this.maxReceiptBytes)
      throw Error('ENIGMA receipt capacity full');
  }
  commit(rows) {
    const raw = JSON.stringify(rows);
    this.checkCapacity(rows);
    const tmp = this.file + '.' + crypto.randomBytes(12).toString('hex') + '.tmp';
    try { fs.writeFileSync(tmp, raw, {flag:'wx',mode:0o600}); fs.renameSync(tmp,this.file); }
    catch(e) { try { fs.unlinkSync(tmp); } catch(_) {} throw e; }
    this.rows = rows;
  }
  prune() {
    const live = this.rows.filter(r => r.expiresAt > this.now());
    if (live.length !== this.rows.length) this.commit(live);
  }
  enqueue(envelope, expiry) {
    this.prune();
    const {sessionId,role,messageId,time,cipherType,ciphertext} = envelope;
    const digest = crypto.createHash('sha256').update(JSON.stringify([time,cipherType,ciphertext])).digest('hex');
    const r = {sessionId,role,messageId,time,cipherType,ciphertext,digest,expiresAt:expiry,acked:false};
    if (!this.valid(r) || expiry <= this.now()) throw Error('Invalid ENIGMA envelope');
    const old = this.rows.find(x => x.sessionId===sessionId && x.role===role && x.messageId===messageId);
    if (old) { if(old.digest!==digest) throw Error('ENIGMA message ID conflict'); return old.acked?'acked':'queued'; }
    if (this.rows.filter(x=>x.sessionId===sessionId && !x.acked).length >= this.maxPerSession) throw Error('ENIGMA session queue full');
    this.commit([...this.rows,r]); return 'queued';
  }
  list(sessionId,role) {
    this.prune();
    return this.rows.filter(r=>r.sessionId===sessionId && r.role===role && !r.acked).map(r=>({sessionId:r.sessionId,role:r.role,messageId:r.messageId,time:r.time,cipherType:r.cipherType,ciphertext:r.ciphertext,e2ee:true,e2eeVersion:2,e2eeProtocol:'signal'}));
  }
  ack(sessionId,role,messageId) {
    this.prune();
    const r = this.rows.find(x=>x.sessionId===sessionId && x.role===role && x.messageId===messageId);
    if(!r) return false;
    if(!r.acked) { const {ciphertext,cipherType,...rest}=r; this.commit(this.rows.map(x=>x===r?{...rest,acked:true}:x)); }
    return true;
  }
  removeSession(sessionId) {
    const next=this.rows.filter(r=>r.sessionId!==sessionId);
    if(next.length!==this.rows.length) this.commit(next);
  }
}
module.exports = { EnigmaDeliveryQueue };
