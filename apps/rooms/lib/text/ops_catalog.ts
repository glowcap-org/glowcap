// What each operator capability and its pane is called.
//
// Navigation and Settings name them before any pane has loaded, so these stay
// apart from what the panes themselves say in `ops.ts`.

export const opsListenersLabel = "Administer listeners";
export const opsListenersShort = "Listeners";
export const opsListenersLead = "Lists this server’s live listeners and lets you bring them up or down.";
export const opsDiagnosticsLabel = "Inspect this server";
export const opsDiagnosticsShort = "Inspect";
export const opsDiagnosticsLead = "Lists what this server is holding and shows its deployment.";
export const opsIrcLabel = "IRC gateway";
export const opsIrcShort = "IRC";
export const opsIrcLead = "Bridges IRC channels into this server as ordinary rooms.";
export const opsOperatorLabel = "Operator";
export const opsOperatorShort = "Operator";
export const opsOperatorLead =
	"Lists and changes the links, names and live connections this server has issued, and approves deployment repairs.";
export const opsPeeringLabel = "Directory peering";
export const opsPeeringShort = "Peering";
export const opsPeeringLead = "Lists a durable room from another server here, for this connection.";
/** The toggle with a privacy consequence, so the sentence read before
 * flipping it says so.
 *
 * What a browser publishes is the field list in
 * `rust/runtime/src/trace/publish.rs`: who the session talked to, over what,
 * which operations ran and how big they were. Message bytes are not in that
 * list, which is why "not the text" is true. If the list gains a payload
 * field, this sentence must change with it. */
export const opsTraceLabel = "Live trace";
export const opsTraceShort = "Trace";
export const opsTraceLead =
	"Publishes which peers this session talks to and what it does with them, direct messages included. Not the text of your messages.";
/** Destinations in the operations navigation. */
export const opsPaneListeners = "Listeners";
export const opsPaneOperator = "Operator";
export const opsPageDeployment = "Deployment";
export const opsPaneIrc = "IRC";
export const opsPanePeering = "Peering";
export const opsPaneVisualizer = "Visualizer";
