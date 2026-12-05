import { readFile } from "node:fs/promises";
import { performance } from "node:perf_hooks";
import { battle, prepareRobotModules, resumable, tournament } from "../../site/wasi-shim.js";

const module = await WebAssembly.compile(await readFile(process.argv[2]));
const catalog = JSON.parse(await readFile("site/robots.json", "utf8"));
const anchor = catalog.find((r) => r.name === "sniper");
const others = catalog.filter((r) => r !== anchor);
let battles = 0;
function assert(ok, label) { if (!ok) throw new Error(label); }
function comparable(report) {
  const copy = { ...report };
  delete copy.frameBuffer;
  delete copy.engines;
  if (copy.robots) copy.robots = copy.robots.map(({ engine, ...robot }) => robot);
  return JSON.stringify(copy);
}
async function compareBattle(robots, seed, limit = 3000) {
  const robotModules = await prepareRobotModules(module, robots);
  assert(robotModules.every(Boolean), `bundled robot could not compile: ${robots.map((r) => r.name)}`);
  const options = { maxFrames: 100, engine: "compiled", robotModules };
  const compiled = await battle(module, robots, seed, limit, 300, options);
  const interpreted = await battle(module, robots, seed, limit, 300, { maxFrames: 100 });
  assert(!compiled.trapped && !interpreted.trapped, `battle trapped: ${compiled.stderr || interpreted.stderr}`);
  assert(compiled.robots.every((r) => r.engine === "wasm"), "compiled engine marker missing");
  assert(comparable(compiled) === comparable(interpreted), `report mismatch: ${robots.map((r) => r.name)}, seed ${seed}`);
  assert(Buffer.compare(Buffer.from(compiled.frameBuffer), Buffer.from(interpreted.frameBuffer)) === 0,
    `frame mismatch: ${robots.map((r) => r.name)}, seed ${seed}`);
  battles++;
}
for (const robot of catalog) {
  for (const seed of [1, 2, 3]) {
    await compareBattle([robot, anchor], seed);
    await compareBattle([robot, anchor, others[0], others[1]], seed);
  }
}
const eight = catalog.slice(0, 8);
const eightModules = await prepareRobotModules(module, eight);
assert(eightModules.every(Boolean), "eight robot tournament source could not compile");
const compiledTournament = await tournament(module, eight, 7, 3000, { engine: "compiled", robotModules: eightModules });
const interpretedTournament = await tournament(module, eight, 7, 3000);
assert(!compiledTournament.trapped && !interpretedTournament.trapped, "tournament trapped");
assert(Object.values(compiledTournament.engines).every((engine) => engine === "wasm"), "tournament engine marker missing");
assert(comparable(compiledTournament) === comparable(interpretedTournament), "full tournament report mismatch");

// A rejected entrant must not shift which module the others run: modules
// are prepared per request entry, and the tournament drops the bad one.
const withBad = [{ name: "bad", source: "if x\n" }, ...catalog.slice(0, 5)];
const withBadModules = await prepareRobotModules(module, withBad);
const compiledWithBad = await tournament(module, withBad, 3, 3000, { engine: "compiled", robotModules: withBadModules });
const interpretedWithBad = await tournament(module, withBad, 3, 3000);
assert(!compiledWithBad.trapped && !interpretedWithBad.trapped, "tournament with a rejected entrant trapped");
assert(compiledWithBad.rejected.length === 1, "bad entrant was not rejected");
assert(Object.values(compiledWithBad.engines).every((engine) => engine === "wasm"), "tournament with a rejected entrant fell back");
assert(comparable(compiledWithBad) === comparable(interpretedWithBad), "tournament with a rejected entrant: compiled differs");

// Tickets f583a23702 and 5ef8ce2c9b: compiled robots must match the
// interpreter when tan overflows (the robot fails, the match goes on) and
// when a restart reruns top-level code (its puts, its rand, its actuators),
// including the restart after a call-depth error.
const target = catalog.find((r) => r.name === "target");
for (const robot of [
  { name: "tan", source: 'main("tan") do\n  puts tan(90)\n  while true\n    sleep\n  end\nend\n' },
  { name: "toplevel", source: 'puts 7\nmain("toplevel") do\n  sleep\nend\n' },
  // Ticket 69c06d031b: a name read before it is set is the interpreter's
  // runtime error, not a silent 0.
  { name: "unsetlocal", source: 'main("unsetlocal") do\n  if speed > 0\n    y = 1\n  end\n  puts y\n  while true\n    sleep\n  end\nend\n' },
  { name: "unsetopassign", source: 'main("unsetopassign") do\n  if speed > 0\n    y = 1\n  end\n  y += 1\n  while true\n    sleep\n  end\nend\n' },
  { name: "earlyglobal", source: 'def f()\n  g\nend\nputs f()\nglobal(g, 5)\nmain("earlyglobal") do\n  puts g\n  sleep\nend\n' },
  { name: "earlyconstant", source: 'def f()\n  k\nend\nputs f()\nk = 3\nmain("earlyconstant") do\n  puts k\n  sleep\nend\n' },
  { name: "setlater", source: 'main("setlater") do\n  y = 0\n  while true\n    if y > 2\n      z = y\n    end\n    y += 1\n    if y > 4\n      puts z\n    end\n    sleep\n  end\nend\n' },
  { name: "nestedconstant", source: 'if speed == 0\n  k = 5\nend\nmain("nestedconstant") do\n  if speed > 0\n    k = 1\n  end\n  puts k\n  sleep\nend\n' },
  { name: "initconstant", source: 'global(g, k = 5)\nmain("initconstant") do\n  if speed > 0\n    k = 1\n  end\n  puts k\n  sleep\nend\n' },
  { name: "paramname", source: 'def f()\n  1\nend\ndef adjust(f)\n  f += 1\n  f\nend\nmain("paramname") do\n  puts adjust(2)\n  sleep\nend\n' },
  { name: "clash", source: 'def f()\n  7\nend\nmain("clash") do\n  if speed > 0\n    f = 1\n  end\n  puts f\n  sleep\nend\n' },
  { name: "aimunset", source: 'def aim(angle)\n  angle\nend\nmain("aimunset") do\n  if speed > 0\n    aim = 90\n  end\n  puts aim(aim)\n  sleep\nend\n' },
  { name: "aimset", source: 'def aim(angle)\n  angle\nend\nmain("aimset") do\n  aim = 90\n  puts aim(aim)\n  sleep\nend\n' },
  { name: "aimdeep", source: 'def aim(angle)\n  angle\nend\ndef descend(n)\n  if n > 0\n    descend(n - 1)\n  else\n    if speed > 0\n      aim = 1\n    end\n    aim\n  end\nend\nmain("aimdeep") do\n  descend(199)\n  sleep\nend\n' },
  { name: "manyconstants", source: 'k0 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk1 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk2 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk3 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk4 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk5 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk6 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk7 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk8 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk9 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk10 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk11 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk12 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk13 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk14 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk15 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk16 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk17 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk18 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk19 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk20 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk21 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk22 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk23 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nk24 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\nmain("manyconstants") do\n  sleep\nend\n' },
  { name: "redeclare", source: 'global(heading, 0)\ndef reset()\n  global(heading, 90)\nend\nmain("redeclare") do\n  reset()\n  puts heading\n  sleep\nend\n' },
  { name: "manylocals", source: 'main("manylocals") do\n  k0 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k1 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k2 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k3 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k4 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k5 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k6 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k7 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k8 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k9 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k10 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k11 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k12 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k13 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k14 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k15 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k16 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k17 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k18 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k19 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k20 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k21 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k22 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k23 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  k24 = 0 + 1 + 2 + 3 + 4 + 5 + 6 + 7 + 8\n  sleep\nend\n' },
  { name: "redeclareconstant", source: 'heading = 0\nmain("redeclareconstant") do\n  global(heading, 90)\n  puts heading\n  sleep\nend\n', fallback: true },
  // Ticket 4a444ae142: a direct top-level assignment or a global's
  // initializer runs with no frame, so its calls may go one deeper.
  { name: "topassign", source: 'def descend(n)\n  if n > 0\n    descend(n - 1)\n  end\n  0\nend\nk = descend(200)\nmain("topassign") do\n  puts k\n  sleep\nend\n' },
  { name: "topglobal", source: 'def descend(n)\n  if n > 0\n    descend(n - 1)\n  end\n  0\nend\nglobal(k, descend(200))\nmain("topglobal") do\n  puts k\n  sleep\nend\n' },
  { name: "topputs", source: 'def descend(n)\n  if n > 0\n    descend(n - 1)\n  end\n  0\nend\nk = 0\nputs descend(200)\nmain("topputs") do\n  puts k\n  sleep\nend\n' },
  { name: "topassign201", source: 'def descend(n)\n  if n > 0\n    descend(n - 1)\n  end\n  0\nend\nk = descend(201)\nmain("topassign201") do\n  puts k\n  sleep\nend\n' },
  { name: "deeperror", source: 'puts 7\ndef down(n)\n  down(n + 1)\nend\nmain("deeperror") do\n  down(0)\nend\n' },
  { name: "toprand", source: 'drive(rand(360), 50)\nglobal(g, rand(100))\nmain("toprand") do\n  puts g\n  sleep\nend\n' },
]) {
  const robots = [robot, target];
  const modules = await prepareRobotModules(module, robots);
  // `fallback`: refused before compiling, it must run on the interpreter
  assert(robot.fallback ? modules[0] === null : modules[0], `${robot.name} ${robot.fallback ? "compiled instead of falling back" : "did not compile"}`);
  const compiled = await battle(module, robots, 1, 3000, 300, { engine: "compiled", robotModules: modules, maxFrames: 100 });
  const interpreted = await battle(module, robots, 1, 3000, 300, { maxFrames: 100 });
  assert(!compiled.trapped, `${robot.name}: compiled match trapped: ${compiled.stderr}`);
  assert(compiled.robots[0].engine === (robot.fallback ? "interpreter" : "wasm"), `${robot.name}: ran on the wrong engine`);
  assert(comparable(compiled) === comparable(interpreted),
    `${robot.name}: compiled differs from interpreted: ${comparable(compiled).slice(0, 300)} vs ${comparable(interpreted).slice(0, 300)}`);
}
// A global declared inside a block is refused before compiling (the
// compiled robot would make it a local), without a trap, and the robot
// runs on the interpreter.
{
  const blockglobal = { name: "blockglobal", source: 'if speed > 0\n  g = 1\nend\nmain("blockglobal") do\n  global(g, 7)\n  puts g\n  sleep\nend\n' };
  const refusal = await resumable(module, blockglobal.source);
  assert(!refusal.trapped && /global g declared inside a block/.test(refusal.error || ""), `block global was not refused before compiling: ${JSON.stringify(refusal).slice(0, 200)}`);
  const robots = [blockglobal, target];
  const modules = await prepareRobotModules(module, robots);
  assert(modules[0] === null, "block global compiled instead of falling back");
  const compiled = await battle(module, robots, 1, 600, 300, { engine: "compiled", robotModules: modules, maxFrames: 50 });
  const interpreted = await battle(module, robots, 1, 600, 300, { maxFrames: 50 });
  assert(!compiled.trapped && compiled.robots[0].engine === "interpreter", "block global did not run on the interpreter");
  assert(comparable(compiled) === comparable(interpreted), "block global fallback differs from the interpreter");
}
const printer = { name: "printer", source: 'main("printer") do\n puts "hello"\n while true\n  sleep\n end\nend\n' };
const fallbackModules = await prepareRobotModules(module, [printer, anchor]);
assert(fallbackModules[0] === null && fallbackModules[1], "unsupported source did not fall back");
const fallback = await battle(module, [printer, anchor], 1, 300, 300,
  { engine: "compiled", robotModules: fallbackModules, maxFrames: 100 });
assert(fallback.robots[0].engine === "interpreter" && fallback.robots[1].engine === "wasm", "per robot fallback failed");
assert(fallback.robots[0].output.some((line) => line.text === "hello"), "fallback robot did not run");

// This also exercises reentry into Crystal from env imports while a long
// four robot fight and every match of an eight robot tournament are live.
const four = catalog.slice(0, 4);
const fourModules = await prepareRobotModules(module, four);
const timed = {};
// Best of three for each engine: single runs varied by nearly 2x (warm-up).
for (const engine of ["compiled", "interpreter"]) {
  for (let run = 0; run < 3; run++) {
    const start = performance.now();
    const report = await battle(module, four, 1, 60000, 300,
      { engine, robotModules: fourModules, maxFrames: 500 });
    assert(!report.trapped && report.cycles > 0, `${engine} stress fight failed`);
    const ms = Math.round(performance.now() - start);
    timed[engine] = Math.min(timed[engine] ?? ms, ms);
  }
}
// The interpreter is the yardstick for a compiled-engine slowdown. Since the
// step interpreter stopped allocating per cycle (it was about 200 ms here,
// against 136 ms compiled; now about 75 ms against 150 ms), compiled robots
// run at about twice its time, so the guard allows three times.
assert(timed.compiled <= timed.interpreter * 3,
  `compiled 60,000-cycle fight was more than 3x slower: ${JSON.stringify(timed)}`);
const stress = await tournament(module, eight, 11, 60000, { engine: "compiled", robotModules: eightModules });
assert(!stress.trapped && !stress.error && stress.fight_count > 0, "full eight robot stress tournament failed");
console.log(JSON.stringify({ ok: true, battles, tournamentFights: compiledTournament.fight_count,
  stressTournamentFights: stress.fight_count, milliseconds: timed }));
