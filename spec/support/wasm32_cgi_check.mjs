// CI driver for spec/wasm32_cgi_spec.cr: runs a wasm32 build of the Fossil
// CGI (src/web/cgi.cr) as a WASI Preview 1 command, the way the WASM host
// API runs an app: a fresh instance per request, CGI variables as its whole
// environment, the request body on stdin, the response on stdout, no
// preopened directories. Prints one JSON line: how the instance ended and
// what it wrote.
//
//   node spec/support/wasm32_cgi_check.mjs CGI.wasm BODY-FILE [--robots=FILE] [--query-error=TEXT] [--query-reply=FILE] [NAME=VALUE ...]
//
// The host's `console_host` module is a stand-in (DEBT.md): its `query`
// doesn't run the SQL it's given. It serves the rows in --robots FILE (a
// JSON list of [hex name, hex artifact or null, size], as HOST_SQL's columns
// come back; none by default), the way the app's
// saved-robot query pages them: names after the first argument, in name
// order, as many as the SQL's LIMIT; with --query-error=TEXT it refuses every query with
// {"error": TEXT}; with --query-reply=FILE it answers every query with that
// file's bytes as they are. `reply` copies the last reply, as the real call does.
// `queries` in the report counts the query calls.
//
// `memory_bytes` is the instance's linear memory when it ended: the WASM
// host API caps a request at 128 MiB, and Crystal's allocator on wasm32
// never frees, so this is the request's peak.
//
// `trapped` is true when the instance ended in a WebAssembly trap (Crystal
// 1.18.2's `raise` on wasm32 prints the exception and traps instead of
// unwinding to a `rescue`), so the response it had written is unusable.
import { readFileSync, openSync, closeSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { WASI } from "node:wasi";

const [, , modulePath, bodyPath, ...rest] = process.argv;
let robots = [];
let queryError = null;
let queryReply = null;
const pairs = [];
for (const arg of rest) {
  if (arg.startsWith("--robots=")) robots = JSON.parse(readFileSync(arg.slice(9), "utf8"));
  else if (arg.startsWith("--query-error=")) queryError = arg.slice(14);
  else if (arg.startsWith("--query-reply=")) queryReply = readFileSync(arg.slice(14));
  else pairs.push(arg);
}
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

let instance = null;
let lastReply = new Uint8Array(0);
let queries = 0;
const memory = () => new Uint8Array(instance.exports.memory.buffer);
const consoleHost = {
  query(address, size) {
    queries += 1;
    const request = JSON.parse(new TextDecoder().decode(memory().slice(address, address + size)));
    if (queryReply !== null) {
      lastReply = new Uint8Array(queryReply);
      return lastReply.length;
    }
    let reply;
    if (queryError !== null) {
      reply = { error: queryError };
    } else if (typeof request.sql !== "string" || !Array.isArray(request.args)) {
      reply = { error: "a query needs sql and args" };
    } else {
      // The page size is the SQL's own LIMIT, so the stand-in can't page
      // differently from the query it stands in for.
      const limit = request.sql.match(/LIMIT (\d+)\s*$/);
      if (!limit) {
        reply = { error: "the stand-in needs a query ending in LIMIT N" };
      } else {
        const after = request.args[0] ?? "";
        // Fixture rows are as HOST_SQL's columns come back: the name in hex.
        // Compare names as bytes, as SQLite does, not as JavaScript strings.
        const key = (hex) => Buffer.from(hex, "hex");
        const cursor = Buffer.from(after, "utf8");
        const rows = robots.filter(([name]) => Buffer.compare(key(name), cursor) > 0).sort(([a], [b]) => Buffer.compare(key(a), key(b))).slice(0, Number(limit[1]));
        reply = { rows };
      }
    }
    lastReply = new TextEncoder().encode(JSON.stringify(reply));
    return lastReply.length;
  },
  reply(address, capacity) {
    const count = Math.min(capacity, lastReply.length);
    memory().set(lastReply.subarray(0, count), address);
    return count;
  },
};
let exit = null;
let trapped = false;
let memoryBytes = null;
try {
  const module = await WebAssembly.compile(readFileSync(modulePath));
  instance = await WebAssembly.instantiate(module, { ...wasi.getImportObject(), console_host: consoleHost });
  try {
    exit = wasi.start(instance);
  } finally {
    memoryBytes = instance.exports.memory.buffer.byteLength;
  }
} catch (e) {
  if (!(e instanceof WebAssembly.RuntimeError)) throw e;
  trapped = true;
}
for (const fd of [stdin, stdout, stderr]) closeSync(fd);
const report = {
  exit,
  trapped,
  memory_bytes: memoryBytes,
  queries,
  stdout: readFileSync(outPath, "utf8"),
  stderr: readFileSync(errPath, "utf8"),
};
rmSync(dir, { recursive: true });
process.stdout.write(JSON.stringify(report));
