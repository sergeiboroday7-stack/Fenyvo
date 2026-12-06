'use strict';
const fs=require('node:fs');
const path=require('node:path');
const {EnigmaUnifiedStore}=require('./server_enigma_unified_store.cjs');
class EnigmaStoreRegistry {
  constructor(directory,{isAuthorized,maxScopes=2048}={}){
    if(typeof isAuthorized!=='function' || !Number.isSafeInteger(maxScopes) || maxScopes<2)throw Error('Invalid registry configuration');
    this.directory=directory;this.isAuthorized=isAuthorized;this.maxScopes=maxScopes;this.stores=new Map();
    fs.mkdirSync(directory,{recursive:true,mode:0o700});
  }
  key(sessionId,role){
    if(typeof sessionId!=='string' || !/^[a-f0-9]{48}$/.test(sessionId) || !['owner','guest'].includes(role))throw Error('Invalid scope');
    return sessionId+'.'+role;
  }
  access(sessionId,role){
    const key=this.key(sessionId,role);
    if(this.isAuthorized(sessionId,role)!==true)throw Error('Inactive session');
    if(!this.stores.has(key)){
      if(this.stores.size>=this.maxScopes)throw Error('Registry capacity exceeded');
      const file=path.join(this.directory,key+'.json');
      if(!fs.existsSync(file) && fs.readdirSync(this.directory).filter(n=>/^[a-f0-9]{48}\.(owner|guest)\.json$/.test(n)).length>=this.maxScopes)throw Error('Persistent scope capacity exceeded');
      this.stores.set(key,new EnigmaUnifiedStore(this.directory,sessionId,role));
    }
    return this.stores.get(key);
  }
  enqueue(sessionId,role,sequence,envelope){return this.access(sessionId,role).enqueue(sequence,envelope);}
  confirm(sessionId,role,sequence,side){return this.access(sessionId,role).confirm(sequence,side);}
  peek(sessionId,role){return this.access(sessionId,role).peek();}
  snapshot(sessionId,role){return this.access(sessionId,role).snapshot();}
  removeEnded(sessionId){
    const keys=['owner','guest'].map(role=>this.key(sessionId,role));
    if(['owner','guest'].some(role=>this.isAuthorized(sessionId,role)!==false))throw Error('Session still active or uncertain');
    for(const key of keys){
      this.stores.delete(key);
      try{fs.unlinkSync(path.join(this.directory,key+'.json'));}catch(e){if(e.code!=='ENOENT')throw e;}
    }
  }
}
module.exports={EnigmaStoreRegistry};
