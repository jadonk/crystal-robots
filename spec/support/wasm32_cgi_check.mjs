// CI driver for spec/wasm32_cgi_spec.cr: runs a wasm32 build of the Fossil
// CGI (src/web/cgi.cr) as a WASI Preview 1 command, the way the WASM host
// API runs an app: a fresh instance per request, CGI variables as its whole
// environment, the request body on stdin, the response on stdout, no
// preopened directories. Prints one JSON line: how the instance ended and
// what it wrote.
//
//   node spec/support/wasm32_cgi_check.mjs CGI.wasm BODY-FILE [NAME=VALUE ...]
//
// `trapped` is true when the instance ended in a WebAssembly trap (Crystal
// 1.18.2's `raise` on wasm32 prints the exception and traps instead of
// unwinding to a `rescue`), so the response it had written is unusable.
import { readFileSync, openSync, closeSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WASI } from "node:wasi";

const [, , modulePath, bodyPath, ...pairs] = process.argv;
const env = {};
for (const pair of pairs) {
  const at = pair.indexOf("=");
  env[pair.slice(0, at)] = pair.slice(at + 1);
}

const dir = mkdtempSync(join(tmpdir(), "crd-wasm32-cgi-"));
const outPath = join(dir, "stdout");
const errPath = join(dir, "stderr");
const stdin = openSync(bodyPath, "r");
const stdout = openSync(outPath, "w");
const stderr = openSync(errPath, "w");
const wasi = new WASI({ version: "preview1", args: ["crystal-robots"], env, stdin, stdout, stderr, returnOnExit: true });

let exit = null;
let trapped = false;
try {
  const module = await WebAssembly.compile(readFileSync(modulePath));
  const instance = await WebAssembly.instantiate(module, wasi.getImportObject());
  exit = wasi.start(instance);
} catch (e) {
  if (!(e instanceof WebAssembly.RuntimeError)) throw e;
  trapped = true;
}
for (const fd of [stdin, stdout, stderr]) closeSync(fd);
const report = {
  exit,
  trapped,
  stdout: readFileSync(outPath, "utf8"),
  stderr: readFileSync(errPath, "utf8"),
};
rmSync(dir, { recursive: true });
process.stdout.write(JSON.stringify(report));
