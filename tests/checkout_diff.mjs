import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {withAP2} from "./ap2_driver.mjs";
import {replay} from "./checkout_driver.mjs";
import {cases} from "./checkout_cases.mjs";
import {withServer} from "./http_driver.mjs";

const traces = cases();
const expected = execFileSync(".lake/build/bin/payments",[],{
  encoding:"utf8",input:traces.map(x=>JSON.stringify(x)).join("\n")
}).trim().split("\n").map(x=>JSON.parse(x));
assert.equal(expected.length,traces.length);
let ap2Checks = 0, calls = 0, requests = 0;
const statuses = new Set();
await withAP2(async check => withServer(async observe => {
  for (const [i,trace] of traces.entries()) {
    const result = await replay(trace,observe,(...args)=>{
      ap2Checks++;
      return check(...args);
    });
    assert.deepEqual(result,expected[i],"checkout trace "+i);
    for (const d of result.decisions) {
      statuses.add(d.status);
      calls += d.sdk?.settleCalls ?? 0;
      requests++;
    }
  }
}));
for (const status of ["ready","cached","pending","awaiting","review","reused_tx","sdk_denied",
    "verification_failed","duplicate_request","exact_denied","invalid_identifier","unbound","conflict"])
  assert.ok(statuses.has(status),status);
console.log(`Checkout: ${traces.length} traces, ${requests} submissions, ${ap2Checks} AP2 checks, ${calls} x402 settlement calls match`);
