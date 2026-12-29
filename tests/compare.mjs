import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {mkdtempSync,readFileSync,rmSync,writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";

const dir = mkdtempSync(join(tmpdir(),"payments-test-"));
function check(file,ok=true) {
  const p = spawnSync(process.execPath,["scripts/compare.mjs",file],{encoding:"utf8"});
  if (!ok) {
    assert.equal(p.status,2);
    assert.ok(JSON.parse(p.stderr).error);
    return;
  }
  assert.equal(p.status,0,p.stderr||p.stdout);
  const r = JSON.parse(p.stdout);
  assert.ok(r.match);
  return r;
}

try {
  const input = join(dir,"case.json");
  const custom = (row,ok=true) => {
    writeFileSync(input,JSON.stringify(row));
    return check(input,ok);
  };
  for (const name of ["ap2-boundary","ap2-upward","x402-id","x402-select","x402-percent","x402","checkout","durable"]) {
    const report = check("examples/"+name+".json");
    if (report.mode === "ap2") assert.ok(report.lean.differs);
  }
  const t = JSON.parse(readFileSync("examples/checkout.json"));
  const s = t.submissions[0];
  const terms = s.order.terms;
  assert.equal(custom({mode:"sdk",required:terms,accepted:terms,response:s.first.response})
    .observed.retryable,true);
  assert.equal(custom({mode:"x402-percent",base:"1",bps:"1099999999999999999999999"})
    .observed.amount,null);
  t.policy.allowedPayees[0].id = ""; // check merchant fallback in the host
  const net = "eip155:1";
  s.quote.mandate.network = s.order.terms.network = s.accepted.terms.network = net;
  s.first.response.network = s.second.response.network = net;
  const duplicate = structuredClone(s);
  duplicate.second = {kind:"timeout"};
  t.submissions.push(duplicate);
  const report = custom(t);
  assert.equal(report.observed.permits,1);
  assert.equal(report.observed.decisions[1].status,"cached");
  assert.equal(report.observed.decisions[0].permit.network,net);
  const durable = check("examples/durable.json");
  assert.equal(durable.observed.received.length,1);
  const saved = durable.observed.checkpoint;
  const recovered = custom({mode:"durable",checkpoint:saved,submissions:[],events:[]});
  assert.deepEqual(recovered.observed.checkpoint,saved);
  check("examples/delivered.json",false);
  custom({...t,usage:{uses:0,spent:2**53}},false);
  custom({...t,submissions:[{...s,method:42}]},false);
  console.log("All eight SDK comparison modes, a changed network, merchant fallback and CLI errors passed");
} finally {
  rmSync(dir,{recursive:true,force:true});
}
