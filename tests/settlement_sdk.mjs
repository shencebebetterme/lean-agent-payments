// Compare the recorded SQLite attempts to upstream policy and offer checks.
// No HTTP or settlement calls. Only the original preflight sees a new budget.
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {withAP2} from "./ap2_driver.mjs";
import {identifier, selection} from "./x402_driver.mjs";

let attempts = 0, fresh = 0, refused = 0;
await withAP2(async evaluate => {
  for (const name of ["retry", "pending", "duplicate"]) {
    const doc = JSON.parse(readFileSync(`examples/settlement-${name}.json`, "utf8"));
    let prior = {usage: doc.usage, holds: []};
    for (const frame of doc.frames) {
      const request = doc.requests[frame.request];
      const id = identifier({extension: request.extension, serverRequired: true});
      assert.ok(id.valid && id.requirement);
      assert.equal(id.validated, request.extension.info.id);
      assert.deepEqual(selection({accepted: request.accepted.terms, offers: [request.order.terms],
                                  dynamic: []}), {index: 0});
      attempts++;
      if (!prior.holds.some(row => row.key === id.validated)) {
        const decision = await evaluate(doc.policy, prior.usage, request.payment);
        assert.equal(decision.sdkBudgetCents, 100);
        assert.equal(decision.sdk, frame.exitCode !== 10);
        if (!decision.sdk) {
          assert.equal(prior.usage.spent, 74);
          assert.equal(request.payment.amount, 35);
          refused++;
        }
        fresh++;
      }
      prior = frame.observed;
    }
  }
});
assert.deepEqual([attempts, fresh, refused], [22, 11, 3]);
console.log(`SQLite preflight: ${attempts} x402 IDs and offers, ${fresh} AP2 checks, ${refused} denials`);
