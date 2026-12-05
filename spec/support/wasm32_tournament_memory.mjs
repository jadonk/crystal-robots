// Memory guard for the browser build's tournament (spec/wasm32_spec.cr):
// runs `crd_tournament_run` through the real site/wasi-shim.js and reports
// the browser module's linear memory when it finished. Crystal's allocator
// on wasm32 never frees, so that is the call's peak.
//
//   node spec/support/wasm32_tournament_memory.mjs site/crystal-robots.wasm REQUEST.json
//
// REQUEST is {"robots":[{name,source},...],"seed":N,"limit":N,"engine":E}.
// The shim keeps its instance to itself, so this wraps
// WebAssembly.instantiate (test-only) to find the one that exports
// `crd_tournament_run`; robot modules in compiled mode are skipped.
import { readFile } from "node:fs/promises";
import { tournament, prepareRobotModules } from "../../site/wasi-shim.js";

const [, , modulePath, requestPath] = process.argv;
const compiledModule = await WebAssembly.compile(await readFile(modulePath));
const request = JSON.parse(await readFile(requestPath, "utf8"));

let browserInstance = null;
const instantiate = WebAssembly.instantiate;
WebAssembly.instantiate = async (...args) => {
  const result = await instantiate.apply(WebAssembly, args);
  const instance = result.instance ?? result;
  if (instance.exports?.crd_tournament_run) browserInstance = instance;
  return result;
};

const options = { engine: request.engine };
if (request.engine === "compiled") options.robotModules = await prepareRobotModules(compiledModule, request.robots);
browserInstance = null; // only the tournament's own instance counts
const report = await tournament(compiledModule, request.robots, request.seed, request.limit, options);
process.stdout.write(JSON.stringify({
  trapped: !!report.trapped,
  fight_count: report.fight_count ?? null,
  champion: report.champion ?? null,
  engines: report.engines ? Object.values(report.engines) : [],
  memory_bytes: browserInstance ? browserInstance.exports.memory.buffer.byteLength : null,
}));
