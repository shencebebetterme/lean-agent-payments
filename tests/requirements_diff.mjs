import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {resolvePercentAmount, x402ResourceServer} from "@x402/core/server";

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
  const server = new x402ResourceServer({});
  server.register(terms.network,{scheme:terms.scheme,dynamicExtraFields:row.dynamic});
  const offered = server.findMatchingRequirements(row.offers,
    {x402Version:2,accepted:row.accepted,payload:{}});
  const index = offered === undefined ? null : row.offers.indexOf(offered);
  assert.equal(selected[i].index,index,JSON.stringify(row));
}

const percentages = [];
for (const base of [0n, 1n, 3n, 99n, 100n, 9999n, 10000n, 2n**64n+1n, 2n**256n-1n])
  for (const bps of [0,1,10,99,100,3333,5000,9999,10000,10001,11000,20000])
    percentages.push({mode:"x402-percent",base:String(base),bps:String(bps)});
const amounts = run(percentages);
for (const [i,{base,bps}] of percentages.entries()) {
  const raw = Math.floor(Number(bps)/100) + "." + bps.padStart(2,"0").slice(-2) + "%";
  const amount = resolvePercentAmount(raw,BigInt(base));
  let invoked = false;
  const server = new x402ResourceServer({
    async settle(payload,req) {
      invoked = true;
      assert.equal(req.amount,amount.toString());
      return {success:true, network:req.network,transaction:"fixture",amount:req.amount};
    }
  });
  const req = {...terms,amount:base};
  const settle = server.settlePayment({x402Version:2,accepted:req,payload:{}},
    req,{},undefined,{amount:raw});
  if (amount > BigInt(base)) {
    await assert.rejects(settle,/exceeds the authorized maximum/);
    assert.equal(invoked,false);
    assert.equal(amounts[i].amount,null);
  } else {
    assert.equal((await settle).amount,amounts[i].amount);
    assert.equal(invoked,true);
  }
}
console.log(`x402: ${rows.length} nested offer selections and ${percentages.length} percentage overrides matched`);
