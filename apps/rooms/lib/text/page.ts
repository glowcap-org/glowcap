// What the page says about itself: a part that broke, a copy that was
// refused, a file being chosen or loaded, a change about to be lost, and the
// small notices a shared session raises.

/** A part of the page failed, and the rest did not. */
export const crashTitle = "The page ran into a problem";
export const crashSessionKept = "Your session isn’t lost. It keeps running behind this screen.";
export const crashReload = "Reload";
export const partSessionKept = "Your session is still open, so nothing has been lost.";
export const partTryAgain = "Try again";
export const partWentWrong = "Something in this part of the page went wrong.";
/** A part whose download did not arrive. */
export const partNotLoaded = "Couldn’t load this part of the page.";
export function crashPartTitle(part: string): string {
	return `The ${part} ran into a problem`;
}

/** Product names as they appear in the lockup and browser title. */
export const brandName = "glowcap";
export const brandRooms = "rooms";
export const brandRoomsTitle = "glowcap rooms";

export const chooseAFile = "Choose a file";
export function loadingWhat(what: string): string {
	return `Loading ${what}`;
}
export const anotherAddress = "Another address…";
export const secretPromise = "Sent once, cleared here immediately, and never remembered.";

/** Leaving a form with unsaved changes. */
export const unsavedLead = "Your unsaved changes will be lost.";
/** What it says when the only change is a reason typed for being away, whose
 * menu may have closed over it. */
export const unsavedAwayLead = "The reason you typed for being away will be lost.";
/** What the same question says while the changes are still being saved. */
export const unsavedSavingLead = "Your changes are still being saved. If you leave now, they may not be kept.";
/** What a reload drops when no form is being edited. */
export const unsavedPageLead =
	"The page will reload. Files you picked, text it hasn’t saved, and joins waiting to be retried will be lost.";
export const unsavedKeep = "Keep editing";
export const unsavedDiscard = "Discard changes";
/** What a reader asked to open was ready only after they began typing. */
export const openedWhileTyping =
	"The conversation you opened is in the sidebar. This page stayed because you were typing.";

/** The notices a shared session can raise over the page. */
export const sessionEffectOne = "A session operation needs your decision.";
export function sessionEffectMany(count: number): string {
	return `${count} session operations need your decision.`;
}
export const sessionEffectReview = "Review";
export const sessionPausedSaid = "Your access to this shared session is paused.";
export const sessionAccessNext = {
	paused: "Ask the person who manages your access to resume it. This page will reconnect automatically.",
	revoked: "Ask for a new session link, then attach it in Session settings.",
	outOfScope: "Open Session settings to attach a link for the session you want to use.",
} as const;
export const openSessionSettings = "Open Session settings";
export const sessionReconnecting = "Reconnecting to your session…";
export const sessionOffline = "This device is offline. Rooms will reconnect when the network returns.";
export const sessionStuck = "Rooms can’t reach your session. Check that it’s still running. Rooms will keep trying.";
export const sessionTryNow = "Try now";
export const sessionReload = "Reload";

/** The file viewer and an attachment on a line. */
export function viewerFit(name: string): string {
	return `Fit ${name} to the window`;
}
export function viewerActualSize(name: string): string {
	return `Show ${name} at actual size`;
}
export function fileDownload(name: string): string {
	return `Download ${name}`;
}
export function fileRetry(name: string): string {
	return `Retry ${name}`;
}
export function filePlay(name: string): string {
	return `Play ${name}`;
}
export function viewerTryAgain(name: string): string {
	return `Try ${name} again`;
}
/** What the viewer says of a picture this page could not draw, whose bytes
 * the bar still saves. */
export const svgPreviewName = "SVG preview";
export const viewerPreviewDeferred = "The preview is waiting for space. You can try again or download the file.";
export const viewerNotDrawn = "This picture could not be shown here. Download it to open it elsewhere.";
export function fileLoading(name: string): string {
	return `Loading ${name}`;
}
export function fileUploading(name: string): string {
	return `Uploading ${name}`;
}
export function fileDownloading(name: string): string {
	return `Downloading ${name}`;
}
export const attachmentRetry = "Retry";
export const attachmentPlay = "Play";
export const attachmentShow = "Show";
export function richTextImageLabel(alt: string, destination: string | null): string {
	return `Image: ${alt || destination || "attachment"}`;
}

/** The message stream. A dropped file joins the message being written, as the
 * clip button does. Nothing is sent until the reader sends. */
export const dropToAttach = "Drop to attach";
export const latestMessages = "Latest messages";

/** Who is typing. */
export function typingOne(first: string): string {
	return `${first} is typing…`;
}
export function typingTwo(first: string, second: string): string {
	return `${first} and ${second} are typing…`;
}
export function typingMore(first: string, second: string, more: number): string {
	return `${first}, ${second}, and ${more} more are typing…`;
}

/** This browser refuses to keep anything for this site, so Rooms has nowhere
 * to hold a session. Private windows and strict site settings both do this. */
export const storageBlocked =
	"This browser isn’t letting Rooms keep anything for this site. Allow site data for this page in the browser’s settings, then reload.";
