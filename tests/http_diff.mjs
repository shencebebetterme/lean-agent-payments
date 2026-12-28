// Exercise public SDK methods and the real HTTP serializer, replacing only fetch.
import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {HTTPFacilitatorClient, x402ResourceServer} from "@x402/core/server";
import {SettleError} from "@x402/core/types";

const fixture = JSON.parse(readFileSync("examples/x402.json"));
const network = fixture.order.terms.network;
const endpoint = "https://offline.invalid";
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

let active, verifications, requests;
const originalFetch = globalThis.fetch;
async function simulate(url, options) {
  const path = new URL(url).pathname;
  assert.equal(url,endpoint + path);
  assert.ok(options.signal instanceof AbortSignal);
  if (path === "/supported") {
    assert.equal(options.method,"GET");
    return Response.json({kinds:[{network, scheme:"exact",x402Version:2}]});
  }
  assert.equal(options.method,"POST");
  const body = JSON.parse(options.body);
  assert.equal(body.x402Version,2);
  assert.deepEqual(body.paymentRequirements, active.order.terms);
  assert.deepEqual(body.paymentPayload.accepted, active.accepted.terms);
  assert.equal(body.paymentPayload.resource.url, active.accepted.resource);
  assert.equal(body.paymentPayload.payload.requestId, active.accepted.requestId);
  let item;
  if (path === "/verify") {
    verifications++;
    item = {kind:active.verify};
    if (item.kind === "valid" || item.kind === "denied")
      return Response.json({isValid:item.kind === "valid"});
    if (item.kind === "httpError")
      return Response.json({isValid:false,invalidReason:"declined"},{status:402});
  } else {
    assert.equal(path,"/settle");
    requests.push(options.body);
    assert.ok(requests.length <= 2);
    assert.equal(requests.at(-1), requests[0], "retry body changed");
    item = requests.length === 1 ? active.first : active.second;
    if (item.kind === "result" || item.kind === "httpError")
      return Response.json(item.response,{status:item.kind === "result" ? 200 : 402});
  }
  if (item.kind === "malformed") return Response.json({unexpected:true});
  assert.equal(item.kind, "timeout");
  // Let the client's own AbortSignal expire. The timer just keeps the process alive.
  return new Promise((_, reject) => {
    const guard = setTimeout(() => reject(new Error("timeout did not fire")), 2000);
    const abort = () => {clearTimeout(guard); reject(options.signal.reason);};
    if (options.signal.aborted) abort();
    else options.signal.addEventListener("abort",abort,{once:true});
  });
}

function fields(r) {
  return {network:r.network, transaction:r.transaction, errorReason:r.errorReason ?? ""};
}
async function observe(server,row) {
  active = row;
  verifications = 0;
  requests = [];
  const payload = {x402Version:2,resource:{url:row.accepted.resource},
    accepted:row.accepted.terms,payload:{requestId:row.accepted.requestId}};
  const req = server.findMatchingRequirements([row.order.terms],payload);
  if (!req) return {outcome:"unmatched"};
  try {
    const verified = await server.verifyPayment(payload,req);
    if (!verified.isValid) return {outcome:"denied"};
    const result = await server.settlePayment(payload,req);
    return {outcome:"result",success:result.success,amount:result.amount ?? null,...fields(result)};
  } catch (error) {
    if (error instanceof SettleError) return {outcome:error.name,...fields(error)};
    if (["VerifyError","FacilitatorTimeoutError","FacilitatorResponseError"].includes(error.name))
      return {outcome:error.name};
    throw error;
  }
}

try {
  globalThis.fetch = simulate;
  const client = new HTTPFacilitatorClient({url:endpoint,timeoutMs:30});
  const server = new x402ResourceServer(client);
  server.register(network,{scheme:"exact", defaultAssetTransferMethod:"default",
    paymentFlows:{default:{default:"authorization",supported:["authorization"]}}});
  await server.initialize();
  let blocked = 0;
  for (const [i,row] of rows.entries()) {
    const observed = await observe(server,row);
    const {sdk,canDeliver} = expected[i];
    assert.deepEqual({...observed, verifyCalls:verifications,settleCalls:requests.length},
      sdk, JSON.stringify({i,row}));
    if (canDeliver) {
      assert.ok(observed.success && observed.network === network && observed.transaction);
      assert.ok(observed.amount === null || observed.amount === row.order.terms.amount);
      assert.deepEqual(row.accepted,row.order);
      assert.ok(BigInt(row.mandate.cap) >= BigInt(row.order.terms.amount));
      if (requests.length === 2) assert.equal(row.first.response.transaction,observed.transaction);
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
} finally {
  globalThis.fetch = originalFetch;
}
