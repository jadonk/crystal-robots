import { savedRobotsNote } from "../../site/editor/saved-note.js";

const generic = (status) => `Saved robots could not be loaded (HTTP ${status}).`;
const cases = [
  [503, "text/plain", " Saved robots are off: why\n", "Saved robots are off: why"],
  [503, "Text/Plain; charset=UTF-8", "Saved robots are off: why", "Saved robots are off: why"],
  [503, "text/plain-extra", "<p>no</p>", generic(503)],
  [503, "text/html", "<html>proxy</html>", generic(503)],
  [503, null, "no type", generic(503)],
  [503, "text/plain", "   ", generic(503)],
  [500, "text/plain", "plain but not 503", generic(500)],
];
for (const [status, type, text, want] of cases) {
  const got = savedRobotsNote(status, type, text);
  if (got !== want) throw new Error(`${status} ${type}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
}
console.log(JSON.stringify({ ok: true, cases: cases.length }));
