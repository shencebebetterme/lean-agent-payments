// Public x402 client/server methods and real HTTP encoding. Only fetch is replaced.
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {HTTPFacilitatorClient, x402ResourceServer} from "@x402/core/server";
import {SettleError} from "@x402/core/types";

const fixture = JSON.parse(readFileSync("examples/x402.json"));
const network = fixture.order.terms.network;
let supported;
const endpoint = "https://offline.invalid";
let active, verifications, requests, exchanges;
const originalFetch = globalThis.fetch;
async function simulate(url, options) {
  const path = new URL(url).pathname;
  assert.equal(url,endpoint + path);
  assert.ok(options.signal instanceof AbortSignal);
  if (path === "/supported") {
    assert.equal(options.method,"GET");
    return Response.json({kinds:supported.map(network=>({network, scheme:"exact",x402Version:2}))});
  }
  assert.equal(options.method,"POST");
  const body = JSON.parse(options.body);
  assert.equal(body.x402Version,2);
  assert.deepEqual(body.paymentRequirements, active.order.terms);
  assert.deepEqual(body.paymentPayload.accepted, active.accepted.terms);
  assert.equal(body.paymentPayload.resource.url, active.accepted.resource);
  assert.equal(body.paymentPayload.payload.requestId, active.accepted.requestId);
  if (active.extension)
    assert.deepEqual(body.paymentPayload.extensions["payment-identifier"], active.extension);
  let item;
  if (path === "/verify") {
    verifications++;
    item = {kind:active.verify};
    exchanges?.push({path,body,reply:structuredClone(item)});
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
    exchanges?.push({path,body,reply:structuredClone(item)});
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
  if (row.extension) payload.extensions = {"payment-identifier":row.extension};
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

export async function withServer(run, networks=[network]) {
  supported = [...new Set(networks.length ? networks : [network])];
  globalThis.fetch = simulate;
  try {
    const client = new HTTPFacilitatorClient({url:endpoint,timeoutMs:30});
    const server = new x402ResourceServer(client);
    for (const name of supported) server.register(name,{scheme:"exact", defaultAssetTransferMethod:"default",
      paymentFlows:{default:{default:"authorization",supported:["authorization"]}}});
    await server.initialize();
    return await run(async (row, transcript) => {
      exchanges = transcript;
      const result = await observe(server,row);
      return {...result, verifyCalls:verifications, settleCalls:requests.length};
    });
  } finally {
    exchanges = undefined;
    globalThis.fetch = originalFetch;
  }
}
