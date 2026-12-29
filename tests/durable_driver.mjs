// Serial host with independent optimistic scheduling and receiver state.
// Settlements use only the fixture transport, including replay on restart.
import {isDeepStrictEqual as equal} from "node:util";
import {checkoutSession} from "./checkout_driver.mjs";

export async function durableReplay(row,observe,ap2) {
  const {policy,usage} = row.checkpoint;
  const client = checkoutSession({policy,usage},observe,ap2);
  const log = [], timeline = [], workers = new Map();
  const issued = new Map(), received = new Map(), acked = new Map();

  async function reserve(submission) {
    const before = client.snapshot();
    const decision = await client.submit(submission);
    if (client.snapshot().reservations > before.reservations)
      log.push({op:"reserve",submission});
    const {order,extension,method,operationRef} = submission;
    const permit = decision.permit ? {...decision.permit, key:extension.info.id, method,
      operationRef, resource:order.resource} : null;
    if (permit) issued.set(permit.key, permit);
    return {status:decision.status,permit};
  }

  function deliver(e) {
    const {ticket:t,op} = e;
    const key = t.key;
    if (op === "receive") {
      if (!equal(issued.get(key),t)) return "no_permit";
      if (received.has(key)) return "duplicate_delivery";
      received.set(key,t);
      log.push(e);
      return "applied";
    }
    if (!equal(received.get(key),t)) return "no_receipt";
    if (acked.has(key)) return "already_acked";
    acked.set(key,t);
    log.push(e);
    return "acked";
  }

  for (const w of row.checkpoint.log) {
    const n = log.length;
    if (w.op === "reserve") await reserve(w.submission);
    else deliver(w);
    if (log.length !== n+1) throw Error("independent host rejected checkpoint record "+n);
  }

  for (const e of row.events) {
    const {worker,index} = e;
    let status, permit = null;
    const prepared = workers.get(worker);
    switch (e.op) {
    case "prepare":
      if (prepared) status = "busy";
      else {
        workers.set(worker,{index,revision:client.snapshot().reservations});
        status = "prepared";
      }
      break;
    case "commit":
      if (!prepared) status = "not_prepared";
      else if (index !== prepared.index) status = "wrong_input";
      else {
        workers.delete(worker);
        if (prepared.revision !== client.snapshot().reservations) status = "stale";
        else ({status,permit} = await reserve(row.submissions[index]));
      }
      break;
    case "crash":
      workers.delete(worker);
      status = "crashed";
      break;
    case "restart":
      workers.clear();
      status = "recovered";
      break;
    case "receive":
    case "ack":
      status = deliver(e);
      break;
    default: throw Error("unknown durable event");
    }
    const now = client.snapshot();
    timeline.push({status,permit,reservations:now.reservations,usage:now.usage,
      received:received.size,acked:acked.size});
  }
  const final = client.snapshot();
  return {timeline,usage:final.usage,reservations:final.reservations,issued:[...issued.values()],
    received:[...received.values()],acked:[...acked.values()],
    outbox:[...issued.values()].filter(t=>!acked.has(t.key)),checkpoint:{policy,usage,log}};
}
