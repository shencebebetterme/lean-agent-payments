import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {withAP2} from "./ap2_driver.mjs";
import {withServer} from "./http_driver.mjs";
import {durableReplay} from "./durable_driver.mjs";
import {cases} from "./checkout_cases.mjs";

const sample = JSON.parse(readFileSync("examples/durable.json"));
function interleave({policy,usage,submissions}) {
  const events = [];
  for (const [index,a] of submissions.entries()) {
    const prepare = {op:"prepare",worker:"primary",index};
    const commit = {...prepare,op:"commit"};
    const backup = {...prepare,worker:"backup"};
    const lose = {...commit,worker:"backup"};
    const t = {key:a.extension?.info?.id ?? "",requestId:a.order.requestId,
      network:a.order.terms.network,transaction:a.first.response?.transaction ?? "",
      method:a.method,operationRef:a.operationRef,resource:a.order.resource};
    const receive = {op:"receive",ticket:t}, ack = {op:"ack",ticket:t};
    events.push(prepare,backup,backup,commit,lose,ack,receive,{op:"restart"},
      receive,ack,ack,backup,{op:"crash",worker:"backup"},lose);
  }
  return {mode:"durable",checkpoint:{policy,usage,log:[]},submissions,events};
}
function lean(rows) {
  const raw = execFileSync(".lake/build/bin/payments",[],{
    encoding:"utf8",input:rows.map(row=>JSON.stringify(row)).join("\n")+"\n",maxBuffer:32<<20
  });
  return raw.trim().split("\n").map(x=>JSON.parse(x));
}

const batch = [sample,...cases().map(interleave)];
const [a,b] = batch[2].submissions;
batch.push({...batch[2],submissions:[a,b],events:[
  {op:"prepare",worker:"a",index:0},{op:"commit",worker:"a",index:1},
  {op:"commit",worker:"a",index:0}
]});
const prior = lean([sample])[0].checkpoint;
batch.push({...sample,checkpoint:prior});
const expected = lean(batch);
const statuses = new Set();
let checks = 0, calls = 0, steps = 0;
await withAP2(async check => withServer(async observe => {
  for (const [index,row] of batch.entries()) {
    const observed = await durableReplay(row,async e => {
      const result = await observe(e);
      calls += result.settleCalls;
      return result;
    },(...args)=>{checks++;return check(...args);});
    assert.deepEqual(observed,expected[index],"durable history "+index);
    for (const e of observed.timeline) statuses.add(e.status);
    steps += observed.timeline.length;
  }
}));
for (const name of ["prepared","wrong_input","busy","crashed","not_prepared","stale","recovered",
  "ready","pending","review","exact_denied","sdk_denied","duplicate_delivery","applied","acked",
  "already_acked","no_permit","no_receipt","cached","conflict","reused_tx"]) assert.ok(statuses.has(name),name);
console.log(`Durable: ${batch.length} histories, ${steps} events, ${checks} AP2 checks, ${calls} simulated x402 settlement calls match`);
