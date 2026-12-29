import {readFileSync} from "node:fs";
const example = JSON.parse(readFileSync("examples/checkout.json"));
const plan = (items,policy={},usage=example.usage) =>
  ({...example,policy:{...example.policy,...policy},usage,submissions:items});

function buy(n, change=()=>{}) {
  const e = structuredClone(example.submissions[0]);
  e.extension.info.id = "pay_" + String(n).padStart(20,"0");
  const id = "job-"+n;
  e.quote.mandate.requestId = e.order.requestId = e.accepted.requestId = id;
  e.operationRef = e.quote.operationRef = "normalized-"+id;
  e.first.response.transaction = e.second.response.transaction = "tx-"+n;
  change(e);
  return e;
}

export function cases() {
  const rows = [example];
  rows.push(plan([buy(1),buy(1),buy(1,e=>e.first={kind:"timeout"}),
    buy(1,e=>e.accepted.terms.amount="7"),buy(1,e=>e.extension=buy(2).extension),
    buy(2),buy(3),buy(4),buy(1)]));
  rows.push(plan([buy(1)],{budgetCents:29}));
  const high = 100*2**46+1;
  rows.push(plan([buy(1,e=>e.payment.amount=e.quote.cents=1)],
    {budgetCents:high},{spent:high,uses:0}));
  rows.push(plan([buy(1),buy(2),buy(3)],{maxUses:2}));
  rows.push(plan([buy(1),buy(2)],{budgetCents:100},{spent:70,uses:1}));
  rows.push(plan([buy(1,e=>e.extension=null),buy(1,e=>e.extension.info.id="bad"),
    buy(1,e=>delete e.extension.info.required),buy(1)]));
  for (const fields of [{amount:"49"}, {success:true}, {amount:"49",success:true}, {amount:"50"}])
    rows.push(plan([buy(1,e=>Object.assign(e.first.response,fields)),buy(1)]));
  for (const change of [
    e=>e.method="GET", e=>e.operationRef="other", e=>e.quote.checkoutHash="other",
    e=>e.quote.merchantId="other", e=>e.quote.instrument="other", e=>e.quote.cents=28,
    e=>e.quote.atomic="5000", e=>e.quote.mandate.resource="other",
    e=>e.quote.mandate.cap="49", e=>e.order.terms.network="other",
    e=>e.accepted.terms.payTo="other", e=>e.accepted.terms.maxTimeoutSeconds=20,
    e=>e.payment.payee.id=e.quote.merchantId="other",
    e=>e.payment.instrument=e.quote.instrument="other",
    e=>e.payment.openCheckoutHash=e.quote.checkoutHash="other",
    e=>e.payment.amount=e.quote.cents=60,
  ]) {
    rows.push(plan([buy(1,change),buy(1),buy(1,change),buy(1)]));
  }
  for (const kind of ["denied","timeout","httpError","malformed"])
    rows.push(plan([buy(1,e=>e.verify=kind),buy(1)]));
  const replies = [
    e=>{}, e=>e.second=e.first, e=>e.second={kind:"timeout"}, e=>e.first={kind:"timeout"},
    e=>e.first={kind:"malformed"},e=>e.second.response.transaction="other",
    e=>e.first.response.network="other",e=>e.second.response.amount="49",
    e=>delete e.second.response.amount,e=>e.first=e.second,
    e=>e.second.response.transaction="",e=>e.second.response.errorReason="declined"
  ];
  for (const change of replies) {
    const sameTx = e => {e.first=e.second; e.first.response.transaction="tx-1";};
    rows.push(plan([buy(1,change),buy(1),buy(2,sameTx),buy(2),buy(3)]));
  }
  // Vary request ordering, transaction reuse, and the point at which usage runs out.
  for (let i=0;i<24;i++) {
    const items = [];
    for (let j=0;j<8;j++) {
      const id = (i+5*j)%7;
      items.push(buy(id, replies[(i*5+j)%replies.length]));
    }
    rows.push(plan(items,{budgetCents:100+i,maxUses:2+i%4}));
  }
  return rows;
}
