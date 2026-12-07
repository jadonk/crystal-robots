// Loading saved robots for the editor. The app's own 503 carries its reason
// as text/plain ("Saved robots are off: ..."). Only then is the body read;
// any other failure (another status, or an HTML page from a proxy) gets the
// generic line at once, so markup is never shown as text, and a body that
// fails to arrive still leaves the status.
async function failureNote(response) {
  const generic = `Saved robots could not be loaded (HTTP ${response.status}).`;
  const mediaType = (response.headers.get("Content-Type") || "").split(";")[0].trim().toLowerCase();
  if (response.status !== 503 || mediaType !== "text/plain") return generic;
  try {
    return (await response.text()).trim() || generic;
  } catch {
    return generic;
  }
}

// Fetches url with fetchImpl (the browser's fetch, or a stand-in in specs)
// and answers { robots, note }: the saved robots, or none and the line to
// show the reader. It never rejects: anything unexpected gets the plain
// "could not be loaded" line, as the editor's old handler did.
export async function loadSavedRobots(url, fetchImpl = fetch) {
  try {
    const response = await fetchImpl(url, { credentials: "same-origin" });
    if (!response.ok) return { robots: [], note: await failureNote(response) };
    return { robots: await response.json(), note: null };
  } catch {
    return { robots: [], note: "Saved robots could not be loaded." };
  }
}
