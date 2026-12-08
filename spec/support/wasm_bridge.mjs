// Runs a WebAssembly module for spec/spec_helper.cr's WASMSpec, with every
// import answered by the Crystal side: the robot builtins stay the same
// Compiler::Host the interpreter uses, so a compiled robot and an
// interpreted one are checked against one host.
//
//   node spec/support/wasm_bridge.mjs
//
// One JSON message per line on stdin and stdout.
//   in:  {"op":"load","wasm":BASE64}            first, once
//   out: {"op":"loaded","functions":[...],"globals":[...],"memories":[...]}
//   in:  {"op":"call","fn":NAME,"args":[...]}  or {"op":"global","name":NAME}
//   out: {"op":"result","value":N|null}        or {"op":"trap","message":TEXT}
// While a call runs, each import the module calls is sent out as
//   out: {"op":"import","module":M,"name":NAME,"args":[...]}
//   in:  {"op":"reply","value":N}
// and the module waits for the reply, so the Crystal host answers it in
// order, as an in-process runtime would.
import { readSync, writeSync } from "node:fs";

let pending = Buffer.alloc(0);
const chunk = Buffer.alloc(65536);
const pause = new Int32Array(new SharedArrayBuffer(4));

function readLine() {
  for (;;) {
    const end = pending.indexOf(10);
    if (end >= 0) {
      const line = pending.subarray(0, end).toString();
      pending = pending.subarray(end + 1);
      return JSON.parse(line);
    }
    let n;
    try {
      n = readSync(0, chunk, 0, chunk.length, null);
    } catch (error) {
      if (error.code !== "EAGAIN") throw error;
      Atomics.wait(pause, 0, 0, 1); // stdin is non-blocking: wait 1 ms, try again
      continue;
    }
    if (n === 0) process.exit(0); // the Crystal side closed stdin: done
    pending = Buffer.concat([pending, chunk.subarray(0, n)]);
  }
}

function send(message) {
  writeSync(1, JSON.stringify(message) + "\n");
}

const load = readLine();
const module = new WebAssembly.Module(Buffer.from(load.wasm, "base64"));
const imports = {};
for (const entry of WebAssembly.Module.imports(module)) {
  if (entry.kind !== "function") continue;
  (imports[entry.module] ??= {})[entry.name] = (...args) => {
    send({ op: "import", module: entry.module, name: entry.name, args });
    return readLine().value;
  };
}
const instance = new WebAssembly.Instance(module, imports);
const exported = WebAssembly.Module.exports(module);
send({
  op: "loaded",
  functions: exported.filter((e) => e.kind === "function").map((e) => e.name),
  globals: exported.filter((e) => e.kind === "global").map((e) => e.name),
  memories: exported.filter((e) => e.kind === "memory").map((e) => e.name),
});

for (;;) {
  const request = readLine();
  if (request.op === "call") {
    let value;
    try {
      value = instance.exports[request.fn](...request.args);
    } catch (error) {
      send({ op: "trap", message: String(error?.message ?? error) });
      continue;
    }
    send({ op: "result", value: value ?? null });
  } else if (request.op === "global") {
    send({ op: "result", value: instance.exports[request.name].value });
  } else {
    throw new Error(`wasm_bridge: unknown op ${request.op}`);
  }
}
