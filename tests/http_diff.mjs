// Exercise public SDK methods and the real HTTP serializer, replacing only fetch.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {withServer} from "./http_driver.mjs";

const fixture = JSON.parse(readFileSync("examples/x402.json"));
const network = fixture.order.terms.network;
const response = (success, fields = {}, kind = "result") =>
  ({kind, response:{success, network, transaction:"tx-42", ...fields}});
const pending = {errorReason:"settlement_pending"};
const ok = response(true, {amount:"50"});
const rejected = response(false, {transaction:"",errorReason:"declined"});
const replies = [
  ok, response(true), response(true,{network:"other"}), response(true,{transaction:""}),
  response(true,{transaction:"other"}), response(true,{amount:"51"}), response(true,pending),
  rejected, response(false,pending), response(false,{...pending,network:"other"}),
  response(false,{...pending,transaction:""}), response(false,pending,"httpError"),
  response(false,{...pending,transaction:""},"httpError"),
  response(false,{errorReason:"declined"},"httpError"),
  {kind:"timeout"}, {kind:"malformed"}
];
const rows = replies.flatMap(first => replies.map(second => ({...fixture,first,second})));
for (const verify of ["denied","httpError","timeout","malformed"]) rows.push({...fixture,verify});
for (const change of [{payTo:"other"}, {network:"other"}, {scheme:"other"}, {amount:"51"}])
  rows.push({...fixture,accepted:{...fixture.accepted,terms:{...fixture.accepted.terms,...change}}});
for (const change of [{resource:"wrong"}, {requestId:"other"}])
  rows.push({...fixture,accepted:{...fixture.accepted,...change}});
rows.push({...fixture,mandate:{...fixture.mandate,cap:"49"}});
const expected = execFileSync(".lake/build/bin/payments", [], {
  input:rows.map(r => JSON.stringify(r)).join("\n"),encoding:"utf8"
}).trim().split("\n").map(s => JSON.parse(s));
assert.equal(expected.length,rows.length);

await withServer(async observe => {
  let blocked = 0;
  for (const [i,row] of rows.entries()) {
    const observed = await observe(row);
    const {sdk,canDeliver} = expected[i];
    assert.deepEqual(observed,
      sdk, JSON.stringify({i,row}));
    if (canDeliver) {
      assert.ok(observed.success && observed.network === network && observed.transaction);
      assert.ok(observed.amount === null || observed.amount === row.order.terms.amount);
      assert.deepEqual(row.accepted,row.order);
      assert.ok(BigInt(row.mandate.cap) >= BigInt(row.order.terms.amount));
      if (observed.settleCalls === 2) assert.equal(row.first.response.transaction,observed.transaction);
    }
    if (observed.success && !canDeliver) blocked++;
  }
  const lookup = (first,second) =>
    expected[rows.findIndex(row => row.first === first && row.second === second)];
  assert.equal(lookup(replies[11],ok).canDeliver,true);
  assert.equal(lookup(replies[11],replies[4]).canDeliver,false);
  assert.equal(lookup(replies[9],ok).canDeliver,false);
  assert.equal(lookup(replies[8],replies[8]).state.canRetry,false);
  assert.equal(lookup(replies[8],replies[14]).state.phase,"pending");
  assert.equal(lookup(replies[14],ok).state.phase,"awaiting");
  assert.ok(blocked > 0);
  console.log(`x402 HTTP: ${rows.length} plans matched; ${blocked} SDK success results blocked by ledger`);
});
