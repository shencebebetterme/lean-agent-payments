import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {selection,percentage} from "./x402_driver.mjs";

const terms = JSON.parse(readFileSync("examples/x402.json")).order.terms;
function run(rows) {
  const out = execFileSync(".lake/build/bin/payments", [], {
    encoding:"utf8", input:rows.map(r => JSON.stringify(r)).join("\n")
  }).trim().split("\n").map(line => JSON.parse(line));
  assert.equal(rows.length, out.length);
  return out;
}
const variants = [{}, {name:"x"}, {name:"y"}, {metadata:{}}, {metadata:null},
  {metadata:{k:"v"}}, {metadata:{k:"v",version:1}}, {"metadata.k":"v"},
  {metadata:{k:"v", list:[true, false]}}, {items:[1,2]}, {items:[2,1]},
  {items:[{a:1,b:false}]}, {items:[{b:false,a:1}]}, {items:[{a:1,b:false,c:true}]}];
const rows = [];
for (const dynamic of [[], ["metadata"], ["name","items"]])
  for (const extra of variants) for (const echo of variants) {
    const first = {...terms, extra};
    const accepted = {...terms, extra:echo};
    for (const offers of [[first], [{...terms,amount:"500"}, first, accepted, first]])
      rows.push({mode:"x402-select",offers,dynamic,accepted});
  }
const selected = run(rows);
for (const [i,row] of rows.entries()) {
  assert.deepEqual(selected[i],selection(row),JSON.stringify(row));
}

const percentages = [];
for (const base of [0n, 1n, 3n, 99n, 100n, 9999n, 10000n, 2n**64n+1n, 2n**256n-1n])
  for (const bps of [0,1,10,99,100,3333,5000,9999,10000,10001,11000,20000])
    percentages.push({mode:"x402-percent",base:String(base),bps:String(bps)});
const amounts = run(percentages);
for (const [i,row] of percentages.entries()) {
  assert.deepEqual(amounts[i],await percentage(row),JSON.stringify(row));
}
console.log(`x402: ${rows.length} nested offer selections and ${percentages.length} percentage overrides matched`);
