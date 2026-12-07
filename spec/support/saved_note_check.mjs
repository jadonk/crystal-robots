import { loadSavedRobots } from "../../site/editor/saved-note.js";

// A stand-in for a fetch Response. Reading the body (text or json) resolves
// to body, or rejects when body is an Error; reads counts every read.
function response(status, type, body) {
  const r = {
    status,
    ok: status >= 200 && status < 300,
    reads: 0,
    headers: { get: (name) => (name === "Content-Type" ? type : null) },
    text: () => { r.reads++; return body instanceof Error ? Promise.reject(body) : Promise.resolve(body); },
    json: () => { r.reads++; return body instanceof Error ? Promise.reject(body) : Promise.resolve(JSON.parse(body)); },
  };
  return r;
}

const generic = (status) => `Saved robots could not be loaded (HTTP ${status}).`;
const unreachable = "Saved robots could not be loaded.";
const failed = new Error("body stream failed");
// [status, type, body, expected robots, expected note, expected reads]
const cases = [
  [200, "application/json", '[{"name":"spinner"}]', [{ name: "spinner" }], null, 1],
  [200, "application/json", failed, [], unreachable, 1],
  [503, "text/plain", " Saved robots are off: why\n", [], "Saved robots are off: why", 1],
  [503, "Text/Plain; charset=UTF-8", "Saved robots are off: why", [], "Saved robots are off: why", 1],
  [503, "text/plain", "   ", [], generic(503), 1],
  [503, "text/plain", failed, [], generic(503), 1],
  [503, "text/plain-extra", "<p>no</p>", [], generic(503), 0],
  [503, "text/html", failed, [], generic(503), 0],
  [503, null, "no type", [], generic(503), 0],
  [500, "text/plain", "plain but not 503", [], generic(500), 0],
  [403, "text/plain", failed, [], generic(403), 0],
];
for (const [status, type, body, robots, note, reads] of cases) {
  const r = response(status, type, body);
  let asked = null;
  const got = await loadSavedRobots("/x/wiki-robots.json", (url, opts) => { asked = { url, opts }; return Promise.resolve(r); });
  const label = `${status} ${type}`;
  if (asked.url !== "/x/wiki-robots.json" || asked.opts.credentials !== "same-origin") throw new Error(`${label}: fetched ${JSON.stringify(asked)}`);
  if (JSON.stringify(got) !== JSON.stringify({ robots, note })) throw new Error(`${label}: expected ${JSON.stringify({ robots, note })}, got ${JSON.stringify(got)}`);
  if (r.reads !== reads) throw new Error(`${label}: body read ${r.reads} times, expected ${reads}`);
}
const down = await loadSavedRobots("/x/wiki-robots.json", () => Promise.reject(new Error("offline")));
if (JSON.stringify(down) !== JSON.stringify({ robots: [], note: unreachable })) throw new Error(`fetch rejected: got ${JSON.stringify(down)}`);
// json() on malformed JSON rejects, as a real Response's does
const bad = response(200, "application/json", "[not json");
const malformed = await loadSavedRobots("/x/wiki-robots.json", () => Promise.resolve(bad));
if (JSON.stringify(malformed) !== JSON.stringify({ robots: [], note: unreachable })) throw new Error(`malformed JSON: got ${JSON.stringify(malformed)}`);
// a response that throws when its headers are read still gets the plain line
const odd = { status: 500, ok: false, get headers() { throw new Error("no headers"); } };
const thrown = await loadSavedRobots("/x/wiki-robots.json", () => Promise.resolve(odd));
if (JSON.stringify(thrown) !== JSON.stringify({ robots: [], note: unreachable })) throw new Error(`throwing headers: got ${JSON.stringify(thrown)}`);
console.log(JSON.stringify({ ok: true, cases: cases.length + 3 }));
