'use strict';
const fs=require('node:fs');
const crypto=require('node:crypto');
const model=require('./server_enigma_sequence_state.cjs');
class EnigmaSequenceStore {
  constructor(file){
    this.file=file;
    this.state=fs.existsSync(file)?JSON.parse(fs.readFileSync(file,'utf8')):model.initialState();
    if(!model.validState(this.state))throw Error('Invalid persisted sequence state');
  }
  commit(next){
    if(!model.validState(next))throw Error('Invalid state');
    const tmp=this.file+'.'+crypto.randomBytes(12).toString('hex')+'.tmp';
    let fd;
    try{
      fd=fs.openSync(tmp,'wx',0o600);
      fs.writeFileSync(fd,JSON.stringify(next));
      fs.fsyncSync(fd);
      fs.closeSync(fd); fd=undefined;
      fs.renameSync(tmp,this.file);
    }catch(e){
      if(fd!==undefined){try{fs.closeSync(fd)}catch(_){}}
      try{fs.unlinkSync(tmp)}catch(_){}
      throw e;
    }
    this.state=next;
  }
  accept(sequence,digest){
    const result=model.accept(this.state,sequence,digest);
    if(result.state!==this.state)this.commit(result.state);
    return result.status;
  }
  confirm(sequence,side){
    const next=model.confirm(this.state,sequence,side);
    if(next!==this.state)this.commit(next);
    return this.state.retiredThrough;
  }
  snapshot(){return JSON.parse(JSON.stringify(this.state));}
}
module.exports={EnigmaSequenceStore};
