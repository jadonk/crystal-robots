// The line the editor shows when site/wiki-robots.json fails. The app's own
// 503 carries its reason as text/plain ("Saved robots are off: ..."); any
// other answer (another status, or an HTML page from a proxy) gets the
// generic line, so markup is never shown as text.
export function savedRobotsNote(status, contentType, text) {
  const mediaType = (contentType || "").split(";")[0].trim().toLowerCase();
  const reason = status === 503 && mediaType === "text/plain" ? (text || "").trim() : "";
  return reason || `Saved robots could not be loaded (HTTP ${status}).`;
}
