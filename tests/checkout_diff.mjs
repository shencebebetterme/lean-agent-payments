// Independent serial host around the real AP2 evaluator and public x402 SDK methods.
import assert from "node:assert/strict";
import {execFileSync,spawn} from "node:child_process";
import {createInterface} from "node:readline";
import {isDeepStrictEqual as equal} from "node:util";
import {extractAndValidatePaymentIdentifier, validatePaymentIdentifierRequirement,
  PAYMENT_IDENTIFIER} from "@x402/extensions/payment-identifier";
import {cases} from "./checkout_cases.mjs";
import {withServer} from "./http_driver.mjs";

const traces = cases();
const expected = execFileSync(".lake/build/bin/payments",[],{
  encoding:"utf8",input:traces.map(x=>JSON.stringify(x)).join("\n")
}).trim().split("\n").map(x=>JSON.parse(x));
assert.equal(expected.length,traces.length);
const python = spawn(process.env.PYTHON ?? "python3",["tests/ap2_bridge.py"],{
  stdio:["pipe","pipe","inherit"]
});
const closed = new Promise((resolve,reject)=>{
  python.once("close",resolve);
  python.once("error",reject);
});
const answers = createInterface({input:python.stdout})[Symbol.asyncIterator]();
let ap2Checks = 0, calls = 0, requests = 0;
const statuses = new Set();
async function ap2(policy,usage,payment) {
  python.stdin.write(JSON.stringify({policy,usage,payment})+"\n");
  ap2Checks++;
  const answer = await answers.next();
  assert.equal(answer.done,false,"AP2 evaluator stopped");
  return JSON.parse(answer.value);
}

// Independent host checks, restricted to fixtures with explicit nonempty merchant IDs.
function exact(m,u,p) {
  return p.currency === m.currency && m.minimum <= p.amount && p.amount <= m.maximum &&
    m.allowedPayees.some(v=>v.id === p.payee.id) &&
    m.allowedInstruments.includes(p.instrument) && p.openCheckoutHash === m.reference &&
    u.uses < m.maxUses && u.spent + p.amount <= m.budgetCents;
}
function bound(e) {
  const {quote:q,payment:p,order:o} = e, m = q.mandate, t = o.terms;
  return equal(e.accepted,o) && p.payee.id && p.payee.id === q.merchantId &&
    p.instrument && p.instrument === q.instrument && p.openCheckoutHash === q.checkoutHash &&
    p.currency === "USD" && p.amount === q.cents && p.amount > 0 && t.amount === q.atomic &&
    q.method === e.method && ["POST","GET"].includes(e.method) &&
    q.operationRef && q.operationRef === e.operationRef &&
    o.requestId && m.requestId === o.requestId && o.resource && m.resource === o.resource &&
    t.network && m.network === t.network && t.asset && m.asset === t.asset &&
    t.payTo && m.payTo === t.payTo && t.scheme === "exact" && t.maxTimeoutSeconds > 0 &&
    BigInt(t.amount) > 0n && BigInt(t.amount) <= BigInt(m.cap);
}
const ref = r => JSON.stringify([r.network,r.transaction]);
function grade(e,sdk,reports,seen) {
  let pending;
  for (const item of reports) {
    if (item.kind === "timeout") return pending ? "pending" : "awaiting";
    if (item.kind === "malformed") return "review";
    const r = item.response;
    if (!r.transaction || r.network !== e.order.terms.network ||
        (pending && pending !== r.transaction)) return "review";
    if (item.kind === "result" && r.amount != null && r.amount !== e.order.terms.amount)
      return "review";
    if (item.kind === "result" && r.success) {
      if (r.errorReason || sdk.amount !== e.order.terms.amount) return "review";
      return seen.has(ref(r)) ? "reused_tx" : "ready";
    }
    if (r.errorReason !== "settlement_pending") return "review";
    pending = r.transaction;
  }
  assert.ok(pending);
  return "pending";
}

async function replay(trace,observe) {
  let usage = {...trace.usage}, permits = 0;
  const saved = new Map(), business = new Set(), seen = new Set();
  const decisions = [];
  for (const e of trace.submissions) {
    requests++;
    const payload = e.extension ? {extensions:{[PAYMENT_IDENTIFIER]:e.extension}} : {};
    const {id,validation} = extractAndValidatePaymentIdentifier(payload);
    const req = validatePaymentIdentifierRequirement(payload,true);
    const {extension,verify,first,second,...purchase} = e;
    const requestId = e.order.requestId;
    let status, sdk = null, permit = null, cachedStatus = null;
    if (!id || !validation.valid || !req.valid) status = "invalid_identifier";
    else if (saved.has(id)) {
      const savedRow = saved.get(id);
      if (equal(savedRow.purchase,purchase)) {
        status = "cached";
        cachedStatus = savedRow.status;
      } else status = "conflict";
    } else if (business.has(requestId)) status = "duplicate_request";
    else if (!bound(e)) status = "unbound";
    else {
      const approved = await ap2(trace.policy,usage,e.payment);
      if (!exact(trace.policy,usage,e.payment)) status = "exact_denied";
      else if (!approved) status = "sdk_denied";
      else {
        sdk = await observe(e);
        calls += sdk.settleCalls;
        if (!sdk.settleCalls) status = "verification_failed";
        else {
          const reports = [first,second].slice(0,sdk.settleCalls);
          status = grade(e,sdk,reports,seen);
          if (status === "ready") {
            assert.ok(sdk.success);
            permit = {requestId,network:sdk.network,transaction:sdk.transaction};
            permits++;
          }
          saved.set(id,{purchase,status});
          business.add(requestId);
          for (const r of reports) if (r.response?.transaction) seen.add(ref(r.response));
          usage = {spent:usage.spent+e.payment.amount,uses:usage.uses+1};
        }
      }
    }
    statuses.add(status);
    decisions.push({status,cachedStatus,sdk,usage,permit});
  }
  return {decisions,usage,reservations:saved.size,permits};
}

try {
  await withServer(async observe => {
    for (const [i,trace] of traces.entries())
      assert.deepEqual(await replay(trace,observe),expected[i],"checkout trace "+i);
  });
  for (const status of ["ready","cached","pending","awaiting","review","reused_tx","sdk_denied",
    "verification_failed","duplicate_request","exact_denied","invalid_identifier","unbound","conflict"])
    assert.ok(statuses.has(status),status);
} finally {
  python.stdin.end();
  assert.equal(await closed,0);
}
console.log(`Checkout: ${traces.length} traces, ${requests} submissions, ${ap2Checks} AP2 checks, ${calls} x402 settlement calls match`);
