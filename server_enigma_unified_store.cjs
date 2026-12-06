'use strict';
const fs=require('node:fs');
const path=require('node:path');
const crypto=require('node:crypto');
const model=require('./server_enigma_unified_delivery.cjs');
class EnigmaUnifiedStore {
  constructor(directory,sessionId,role){
    if(typeof sessionId!=='string' || !/^[a-f0-9]{48}$/.test(sessionId) || !['owner','guest'].includes(role))throw Error('Invalid delivery scope');
    this.sessionId=sessionId;this.role=role;
    this.file=path.join(directory,sessionId+'.'+role+'.json');
    if(fs.existsSync(this.file)){
      if(fs.statSync(this.file).size>9437184)throw Error('Persisted scope capacity exceeded');
      const saved=JSON.parse(fs.readFileSync(this.file,'utf8'));
      if(saved.version!==1 || saved.sessionId!==sessionId || saved.role!==role || !model.valid(saved.state))throw Error('Invalid persisted delivery state');
      this.state=saved.state;
    }else{this.state=model.initial();}
  }
  commit(next){
    if(!model.valid(next))throw Error('Invalid state');
    const payload=JSON.stringify({version:1,sessionId:this.sessionId,role:this.role,state:next});
    const size=Buffer.byteLength(payload);
    if(size>9437184)throw Error('Scope capacity exceeded');
    const directory=path.dirname(this.file);
    let total=0;
    for(const name of fs.readdirSync(directory)){
      if(!/^[a-f0-9]{48}\.(owner|guest)\.json$/.test(name))continue;
      const entry=path.join(directory,name);
      if(entry!==this.file)total+=fs.statSync(entry).size;
    }
    if(total+size>67108864)throw Error('Global delivery capacity exceeded');
    const tmp=this.file+'.'+crypto.randomBytes(12).toString('hex')+'.tmp';
    let fd;
    try{
      fd=fs.openSync(tmp,'wx',0o600);
      fs.writeFileSync(fd,payload);
      fs.fsyncSync(fd);fs.closeSync(fd);fd=undefined;
      fs.renameSync(tmp,this.file);
    }catch(e){
      if(fd!==undefined){try{fs.closeSync(fd)}catch(_){}}
      try{fs.unlinkSync(tmp)}catch(_){}
      throw e;
    }
    this.state=next;
  }
  enqueue(n,e){const r=model.enqueue(this.state,n,e);if(r.state!==this.state)this.commit(r.state);return r.status;}
  confirm(n,side){const next=model.confirm(this.state,n,side);this.commit(next);return this.state.sequence.retiredThrough;}
  peek(){return this.state.messages.length?JSON.parse(JSON.stringify(this.state.messages[0])):null;}
  snapshot(){return JSON.parse(JSON.stringify(this.state));}
}
module.exports={EnigmaUnifiedStore};
