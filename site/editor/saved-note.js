// The line the editor shows when site/wiki-robots.json fails. The app's own
// 503 carries its reason as text/plain ("Saved robots are off: ..."). Only
// then is the body read; any other answer (another status, or an HTML page
// from a proxy) gets the generic line at once, so markup is never shown as
// text, and a body that fails to arrive still leaves the status.
export async function savedRobotsNote(response) {
  const generic = `Saved robots could not be loaded (HTTP ${response.status}).`;
  const mediaType = (response.headers.get("Content-Type") || "").split(";")[0].trim().toLowerCase();
  if (response.status !== 503 || mediaType !== "text/plain") return generic;
  try {
    return (await response.text()).trim() || generic;
  } catch {
    return generic;
  }
}
