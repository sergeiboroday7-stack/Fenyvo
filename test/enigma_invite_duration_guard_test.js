'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const source = fs.readFileSync(path.join(__dirname,'..','server.js'),'utf8');
const start = source.indexOf('if (!Number.isSafeInteger(requestedMinutes)');
const end = source.indexOf('const token = crypto.randomBytes',start);
assert.ok(start >= 0 && end > start && end - start < 1200);
const fragment = source.slice(start,end);
const execute = new Function('requestedMinutes','send','ws','requestId',fragment + ' return expiresInMinutes;');
for (const minutes of [1,15,60,1440,10080,43200]) {
  test('accepts duration ' + minutes,()=>{
    const events=[];
    const result=execute(minutes,(...args)=>events.push(args),{},'test');
    assert.equal(result,minutes);
    assert.equal(events.length,0);
  });
}
for (const value of [0,-1,43201,1.5,NaN,Infinity]) {
  test('rejects invalid duration ' + String(value),()=>{
    const events=[];
    const result=execute(value,(...args)=>events.push(args),{},'test');
    assert.equal(result,undefined);
    assert.equal(events.length,1);
    assert.equal(events[0][1],'temporary_contact_created');
    assert.equal(events[0][2].success,false);
    assert.equal(events[0][2].code,'invalid_duration');
  });
}
