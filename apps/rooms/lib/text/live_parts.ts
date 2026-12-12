// What the returning page says about live objects before their code loads:
// the word a wait shows, and the names of the parts that can fail on their
// own. Everything else a live object says loads with its code (`live.ts`,
// `live_opened.ts`).

export const liveLoading = "Loading…";
export const liveOpenedLoadFailed = "Couldn't load the record. Try again to reload Rooms.";
/** A line's views of what it links, as a part of the page that can fail on its own. */
export const liveLinePart = "live card";
/** The part a crash card names when the session chips cannot be drawn. */
export const liveSessionsPart = "agent sessions";
