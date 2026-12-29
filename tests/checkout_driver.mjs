// Independent serial host around the real AP2 evaluator and public x402 SDK methods.
import assert from "node:assert/strict";
import {isDeepStrictEqual as equal} from "node:util";
import {extractAndValidatePaymentIdentifier, validatePaymentIdentifierRequirement,
  PAYMENT_IDENTIFIER} from "@x402/extensions/payment-identifier";

// Match the complete integer policy independently from the SDK's float cap.
function merchant(a,b) {
  if (a.id && b.id) return a.id === b.id;
  return a.name && a.website && a.name === b.name && a.website === b.website;
}
function exact(m,u,p) {
  return p.currency === m.currency && m.minimum <= p.amount && p.amount <= m.maximum &&
    m.allowedPayees.some(v=>merchant(v,p.payee)) &&
    m.allowedInstruments.includes(p.instrument) && p.openCheckoutHash && p.openCheckoutHash === m.reference &&
    u.uses < m.maxUses && BigInt(u.spent)+BigInt(p.amount) <= BigInt(m.budgetCents);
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
    if (r.amount != null && r.amount !== e.order.terms.amount) return "review";
    if (item.kind === "httpError" && r.success) return "review";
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

export function checkoutSession(trace,observe,ap2) {
  let usage = {...trace.usage}, permits = 0;
  const saved = new Map(), business = new Set(), seen = new Set();
  async function submit(e) {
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
      const {sdk:approved} = await ap2(trace.policy,usage,e.payment);
      if (!exact(trace.policy,usage,e.payment)) status = "exact_denied";
      else if (!approved) status = "sdk_denied";
      else {
        sdk = await observe(e);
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
          for (const r of reports)
            if (["result","httpError"].includes(r.kind) && r.response.transaction)
              seen.add(ref(r.response));
          usage = {spent:usage.spent+e.payment.amount,uses:usage.uses+1};
        }
      }
    }
    return {status,cachedStatus,sdk,usage,permit};
  }
  return {submit, snapshot:()=>({usage,reservations:saved.size,permits})};
}

export async function replay(trace,observe,ap2) {
  const host = checkoutSession(trace,observe,ap2);
  const decisions = [];
  for (const e of trace.submissions) decisions.push(await host.submit(e));
  return {decisions,...host.snapshot()};
}

// Keep AP2 context and each actual HTTP request, including a pending reply
// hidden by the public SDK's final result. Skipped calls produce empty slots.
export async function capture(input, observe, ap2) {
  let current;
  const host = checkoutSession(input, row => observe(row, current.http),
    async (policy, usage, payment) => {
      const result = await ap2(policy, usage, payment);
      current.ap2 = {policy, usage, payment, ...result};
      return result;
    });
  const decisions = [], calls = [];
  for (const submission of input.submissions) {
    current = {ap2:null, http:[]};
    decisions.push(await host.submit(submission));
    calls.push(current);
  }
  return {input, observed:{decisions,...host.snapshot()}, calls};
}
