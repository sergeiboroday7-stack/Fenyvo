const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const s = fs.readFileSync(path.join(__dirname,"..","server.js"),"utf8");
const a = s.indexOf("if (type === " + String.fromCharCode(39) + "enigma_direct_invite" + String.fromCharCode(39) + ") {");
const b = s.indexOf("if (type === " + String.fromCharCode(39) + "enigma_direct_invite_pending_get" + String.fromCharCode(39) + ") {",a);
assert.ok(a >= 0 && b > a);
const route = s.slice(a,b);
test("ACK distinguishes acceptance from processing",()=>{
assert.match(route,/let accepted = false;/);
assert.match(route,/accepted = true;/);
assert.match(route,/processed: true, accepted/);
assert.ok(route.indexOf("accepted = true;") > route.indexOf("saveJsonObjectFile(TEMPORARY_CONTACTS_FILE"));
});
