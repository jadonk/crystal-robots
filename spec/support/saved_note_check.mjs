import { savedRobotsNote } from "../../site/editor/saved-note.js";

// A stand-in for a fetch Response: text() resolves to body, or rejects
// when body is an Error; reads counts the calls.
function response(status, type, body) {
  const r = {
    status,
    reads: 0,
    headers: { get: (name) => (name === "Content-Type" ? type : null) },
    text: () => { r.reads++; return body instanceof Error ? Promise.reject(body) : Promise.resolve(body); },
  };
  return r;
}

const generic = (status) => `Saved robots could not be loaded (HTTP ${status}).`;
const failed = new Error("body stream failed");
// [status, type, body, expected line, body read?]
const cases = [
  [503, "text/plain", " Saved robots are off: why\n", "Saved robots are off: why", true],
  [503, "Text/Plain; charset=UTF-8", "Saved robots are off: why", "Saved robots are off: why", true],
  [503, "text/plain", "   ", generic(503), true],
  [503, "text/plain", failed, generic(503), true],
  [503, "text/plain-extra", "<p>no</p>", generic(503), false],
  [503, "text/html", failed, generic(503), false],
  [503, null, "no type", generic(503), false],
  [500, "text/plain", "plain but not 503", generic(500), false],
  [403, "text/plain", failed, generic(403), false],
];
for (const [status, type, body, want, read] of cases) {
  const r = response(status, type, body);
  const got = await savedRobotsNote(r);
  if (got !== want) throw new Error(`${status} ${type}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
  if ((r.reads > 0) !== read) throw new Error(`${status} ${type}: body read ${r.reads} times, expected ${read ? "once" : "never"}`);
}
console.log(JSON.stringify({ ok: true, cases: cases.length }));
