// Offline comparison of a single synthetic input against the pinned SDKs.
// Only JSON matching the Lean profile proceeds to the SDK adapters.
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {isDeepStrictEqual} from "node:util";
import {withAP2} from "../tests/ap2_driver.mjs";
import {withServer} from "../tests/http_driver.mjs";
import {replay} from "../tests/checkout_driver.mjs";
import {durableReplay} from "../tests/durable_driver.mjs";
import {predicates,identifier,selection,percentage} from "../tests/x402_driver.mjs";

async function compare(row,lean) {
  let expected = lean, observed;
  switch (row.mode) {
  case "ap2":
    expected = {sdk:lean.sdk,sdkBudgetCents:lean.sdkBudgetCents};
    observed = await withAP2(check=>check(row.policy,row.usage,row.payment));
    break;
  case "x402":
    if (row.order.terms.scheme !== "exact") throw Error("the HTTP fixture expects exact");
    expected = lean.sdk;
    observed = await withServer(observe=>observe(row), [row.order.terms.network]);
    break;
  case "checkout": {
    const networks = row.submissions.map(s=>s.order.terms.network).filter(n=>n.length);
    observed = await withAP2(check=>
      withServer(observe=>replay(row,observe,check),networks));
    break;
  }
  case "durable": {
    const prior = row.checkpoint.log.filter(w=>w.op === "reserve").map(w=>w.submission);
    const networks = [...prior,...row.submissions].map(s=>s.order.terms.network).filter(Boolean);
    observed = await withAP2(check=>
      withServer(observe=>durableReplay(row,observe,check),networks));
    break;
  }
  case "sdk": observed = await predicates(row); break;
  case "x402-id": observed = identifier(row); break;
  case "x402-select": observed = selection(row); break;
  case "x402-percent": observed = await percentage(row); break;
  default: throw Error("expected ap2, x402, checkout, durable, sdk, x402-id, x402-select or x402-percent");
  }
  return {match:isDeepStrictEqual(expected,observed),mode:row.mode,lean,observed};
}

try {
  if (process.argv.length !== 3) throw Error("usage: node scripts/compare.mjs FILE.json");
  const input = readFileSync(process.argv[2],"utf8");
  const row = JSON.parse(input,(_key,value) => {
    if (typeof value === "number" && !Number.isSafeInteger(value))
      throw Error("the SDK driver requires safe JSON integers");
    return value;
  });
  // Validate the original file before any JS key normalization can hide duplicates.
  const result = execFileSync(".lake/build/bin/payments",[process.argv[2]],{
    encoding:"utf8",maxBuffer:32<<20
  });
  const report = await compare(row,JSON.parse(result));
  console.log(JSON.stringify(report));
  if (!report.match) process.exitCode = 1;
} catch (err) {
  console.error(JSON.stringify({error:String(err.stdout || err.message).trim()}));
  process.exitCode = 2;
}
