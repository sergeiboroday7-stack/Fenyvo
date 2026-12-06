class EnigmaTransitionApprovals {
  constructor() { this.pending = new Map(); }
  request({sessionId, from, to}) {
    if (!sessionId || !from || !to || from === to) return {ok:false};
    const old = this.pending.get(sessionId);
    if (old && Date.now() - old.createdAt > 300000) { this.pending.delete(sessionId); } else if (old) {
      if (old.from === from && old.to === to) return {ok:true, repeated:true};
      return {ok:false};
    }
    if (this.pending.size >= 1024) return {ok:false};
    this.pending.set(sessionId, {from, to, createdAt:Date.now()});
    return {ok:true, repeated:false};
  }
  decide({sessionId, user, accepted}) {
    const record = this.pending.get(sessionId);
    if (!record || record.to !== user || typeof accepted !== `boolean`) return {ok:false};
    if (Date.now() - record.createdAt > 300000) {
      this.pending.delete(sessionId);
      return {ok:false};
    }
    this.pending.delete(sessionId);
    return {ok:true, accepted, from:record.from, to:record.to};
  }
  cancel(sessionId) { this.pending.delete(sessionId); }
}
module.exports = {EnigmaTransitionApprovals};
