// Synthetic AP2 + x402 checkout with a local replacement for fetch.
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import {isDeepStrictEqual} from "node:util";
import {withAP2} from "../tests/ap2_driver.mjs";
import {withServer} from "../tests/http_driver.mjs";
import {capture} from "../tests/checkout_driver.mjs";

try {
  if (process.argv.length !== 3) throw Error("usage: node scripts/observe_checkout.mjs INPUT.json");
  const path = process.argv[2];
  const input = JSON.parse(readFileSync(path,"utf8"), (_key,value) => {
    if (typeof value === "number" && !Number.isSafeInteger(value))
      throw Error("the SDK driver requires safe JSON integers");
    return value;
  });
  if (input.mode !== "checkout") throw Error("expected checkout input");
  const expected = JSON.parse(execFileSync(".lake/build/bin/payments",[path],{maxBuffer:32<<20}));
  const networks = input.submissions.map(s=>s.order.terms.network).filter(Boolean);
  const result = await withAP2(ap2=>withServer(observe=>capture(input,observe,ap2),networks));
  console.log(JSON.stringify(result,null,2));
  if (!isDeepStrictEqual(expected,result.observed)) {
    console.error(JSON.stringify({error:"observation mismatch"}));
    process.exitCode = 1;
  }
} catch (err) {
  console.error(JSON.stringify({error:String(err.stdout || err.message).trim()}));
  process.exitCode = 2;
}
