import assert from "node:assert/strict";
import {execFileSync} from "node:child_process";
import {readFileSync} from "node:fs";
import * as ids from "@x402/extensions/payment-identifier";

const key = ids.PAYMENT_IDENTIFIER;
const example = JSON.parse(readFileSync("examples/x402-id.json"));
const good = example.extension.info.id;
const extensions = [null, {}, {info:null}, {info:false}, {info:{}}, {info:{id:good}},
  {info:{id:good,required:"true"}}, {info:{required:true}}, {info:{required:false}}];
const candidates = ["", good, good+"é", good+"🔑", good+"\n", null, 1, [], {}, false];
for (let i=0;i<=132;i++) candidates.push("Z".repeat(i));
for (let c=0;c<=127;c++) candidates.push(good+String.fromCharCode(c)+"X");
for (const id of candidates) for (const required of [false,true]) extensions.push({info:{id,required}});
const inputs = extensions.flatMap(extension => [false,true].map(serverRequired =>
  ({mode:"x402-id",extension,serverRequired})));
const results = execFileSync(".lake/build/bin/payments", [], {
  input: inputs.map(r => JSON.stringify(r)).join("\n"),encoding:"utf8"
}).trim().split("\n").map(r => JSON.parse(r));
assert.equal(inputs.length,results.length);
for (const [i,{extension,serverRequired}] of inputs.entries()) {
  const payload = extension === null ? {} : {extensions:{[key]:extension}};
  const {id,validation} = ids.extractAndValidatePaymentIdentifier(payload);
  const {valid} = ids.validatePaymentIdentifierRequirement(payload,serverRequired);
  assert.deepEqual(results[i],{valid:validation.valid,validated:id,requirement:valid,
    extracted:ids.extractPaymentIdentifier(payload)}, JSON.stringify(inputs[i]));
  if (typeof extension?.info?.required === "boolean" && typeof extension.info.id === "string") {
    const declared = {[key]:ids.declarePaymentIdentifierExtension(extension.info.required)};
    if (validation.valid) {
      const echoed = ids.appendPaymentIdentifierToExtensions(declared,extension.info.id);
      assert.deepEqual(echoed[key].info,extension.info);
      assert.equal(ids.extractPaymentIdentifier({extensions:echoed}),id);
    } else {
      assert.throws(() => ids.appendPaymentIdentifierToExtensions(declared,extension.info.id));
    }
  }
}
console.log(`x402 payment identifier: ${inputs.length} SDK extension checks match`);
