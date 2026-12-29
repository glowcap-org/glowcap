// The words of the Operations page itself: its index, the head every pane
// shares, and what stands in a pane before its own part arrives. A pane's own
// words are in the module named for it, and load with it. The capabilities and
// panes themselves are named in `ops_catalog.ts`.

export const opsIrcBridgesWhat = "IRC bridges";
export const opsRefresh = "Refresh";
export const opsRefreshing = "Refreshing";
export function opsUnread(what: string): string {
	return `Rooms couldn’t load ${what}.`;
}
export const opsWorkBudgetsKept = "These work budgets are from the last time Rooms could read them.";
export const opsListenersLoading = "listeners";
export const opsPeeredRoomsLoading = "peered rooms";
export const opsVisualizerStatusLoading = "visualizer status";
export const opsOperatorStateLoading = "the operator page";
export const opsDirectoryHoldingsLoading = "what this server holds";
export const opsOperatorPane = "operator page";
export const opsInspectPane = "inspect page";
/** A pane by the name its tab wears, for the card that says it broke. */
export const opsPanePart = (name: string): string => `${name} page`;

export interface OpsInspectSection {
	readonly title: string;
	readonly lead: string;
	readonly empty: string;
}
export const inspectAdmission: OpsInspectSection = {
	title: "Work budgets",
	lead:
		"The rates and caps this directory admits work under, where each setting came from, and how much it admitted, refused, or coalesced.",
	empty: "This directory reports no work budgets.",
};
export const inspectLead =
	"What this directory holds, as the inspect capability sees it. Nothing on this page can be changed.";

/** The operations index and its permission note. */
export const opsEditCapabilitySet = "Edit operations links";
export const opsNeedsAdmin = "Only a link that can administer this session can change these.";
export const opsNotFoundTitle = "Nothing answers this address";
export function opsNotFoundSaid(segment: string): string {
	return `/ops/${segment} isn’t one of the operations pages.`;
}
export const opsPagesSaid = "Each of these pages opens when this session holds a link that fills it.";
export const opsPagesLabel = "Operations pages";
export const opsIndex = "The operations index";
export const opsNothingHeld =
	"Nothing is held yet. Each page below opens when this session takes its link from the server that issued it.";
export const opsBrowserTroubleTitle = "Browser trouble";
/** Which server flag grants an operations capability. */
export function opsMintedWithFlag(flag: string): string {
	return `The server prints this link when started with ${flag}.`;
}

/** The operator page's lead, and the names of the lists both links read. */
export const operatorLead = "What this server holds that you can change, and how it is running.";
export const operatorLinksTitle = "Room entry links";
export const operatorNamesTitle = "Nicknames";
export const operatorNamesLead =
	"A registered nickname holds direct-message inboxes and signaling routes on one exact session.";
export const operatorSessionsTitle = "Peer sessions";

/** A row's button for an act that asks first. */
export function asking(act: string): string {
	return `${act}…`;
}
/** The same button's name for a screen reader, which hears it apart from its
 * row. The words on the button lead, so a voice command that says them finds it. */
export function askingAbout(ask: string, about: string): string {
	return `${ask} ${about}`;
}

/** Said at the door to the Deployment page. */
export const deploymentLead =
	"The rooms and bots this host is set up to run, what has changed since, and the repairs an operator can approve.";
