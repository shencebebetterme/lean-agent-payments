import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {createInterface} from "node:readline";

// Requests are serialized to a single local process. The Python side performs
// the actual SDK call, including all Pydantic conversions.
export async function withAP2(run) {
  const python = spawn(process.env.PYTHON ?? "python3",["tests/ap2_bridge.py"],{
    stdio:["pipe","pipe","inherit"]
  });
  const closed = new Promise(resolve => {
    python.once("close",resolve);
    python.once("error",resolve);
  });
  const answers = createInterface({input:python.stdout})[Symbol.asyncIterator]();
  try {
    return await run(async (policy,usage,payment) => {
      await new Promise((resolve,reject) => {
        python.stdin.write(JSON.stringify({policy,usage,payment})+"\n",
          err => err ? reject(err) : resolve());
      });
      const answer = await answers.next();
      assert.equal(answer.done,false,"AP2 evaluator stopped");
      return JSON.parse(answer.value);
    });
  } finally {
    python.stdin.end();
    const status = await closed;
    if (status instanceof Error) throw status;
    assert.equal(status,0,"AP2 evaluator failed");
  }
}
