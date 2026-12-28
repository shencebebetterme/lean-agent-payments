import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {resolvePercentAmount,x402ResourceServer} from "@x402/core/server";
import * as ids from "@x402/extensions/payment-identifier";

const terms = JSON.parse(readFileSync("examples/x402.json")).order.terms;

export async function predicates(row) {
  const server = new x402ResourceServer({});
  const required = row.required;
  const payload = {x402Version:2, accepted:row.accepted, payload:{}};
  const matches = !!server.findMatchingRequirements([required], payload);
  let calls = 0;
  const facilitator = {
    async settle(p, terms) {
      assert.equal(p, payload);
      assert.equal(terms, required);
      calls++;
      return row.response;
    }
  };
  // The pinned package exposes this TypeScript private method in JS.
  await server.settleWithPendingRetry(facilitator, payload, required);
  assert.ok(calls === 1 || calls === 2);
  return {matches,retryable:calls === 2};
}

export function identifier({extension,serverRequired}) {
  const payload = extension === null ? {} : {extensions:{[ids.PAYMENT_IDENTIFIER]:extension}};
  const {id,validation} = ids.extractAndValidatePaymentIdentifier(payload);
  const {valid} = ids.validatePaymentIdentifierRequirement(payload,serverRequired);
  return {valid:validation.valid,validated:id,requirement:valid,
    extracted:ids.extractPaymentIdentifier(payload)};
}

export function selection(row) {
  const server = new x402ResourceServer({});
  server.register(row.accepted.network,{scheme:row.accepted.scheme,dynamicExtraFields:row.dynamic});
  const offered = server.findMatchingRequirements(row.offers,
    {x402Version:2,accepted:row.accepted,payload:{}});
  const index = offered === undefined ? null : row.offers.indexOf(offered);
  return {index};
}

export async function percentage({base,bps}) {
  const raw = String(BigInt(bps)/100n) + "." + bps.padStart(2,"0").slice(-2) + "%";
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
    return {amount:null};
  } else {
    const observed = (await settle).amount;
    assert.equal(invoked,true);
    return {amount:observed};
  }
}
