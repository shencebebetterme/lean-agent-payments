import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { x402ResourceServer } from "@x402/core/server";

const server = new x402ResourceServer({});
const { order: { terms: required } } = JSON.parse(readFileSync("examples/delivered.json"));
const mutations = [{}, {scheme:"other"}, {network:"eip155:1"}, {asset:"other"},
  {payTo:"other"}, {amount:"51"}, {amount:"9007199254740993"}, {maxTimeoutSeconds:30}];

const rows = [];
for (const change of mutations)
  for (const success of [true, false])
    for (const errorReason of ["", "settlement_pending", "declined"])
      for (const transaction of ["", "tx-42"])
        for (const network of [required.network, "wrong"]) {
          rows.push({mode:"sdk", required, accepted:{...required, ...change},
                     response:{success,errorReason,transaction,network}});
        }

const output = execFileSync(".lake/build/bin/payments", [], {
  encoding: "utf8", input: rows.map(r => JSON.stringify(r)).join("\n")
}).trim().split("\n").map(s => JSON.parse(s));
assert.equal(output.length, rows.length);
for (const [i, row] of rows.entries()) {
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
  assert.deepEqual(output[i], {matches, retryable:calls === 2}, JSON.stringify(row));
}
console.log(`@x402/core result-path retry and terms match on ${rows.length} combinations`);
