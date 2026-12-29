// What a join card says when its room does not open, and how long that stands.

export type JoinError = {
	field: "address" | "room" | "nick" | "form";
	text: string;
	forNick?: string;
	forTarget?: string | null;
	implicitFor?: string;
	suggestion?: string;
	/** Whether it answers a press to connect. It stands only while the card
	 * still has a directory to connect. */
	connecting?: boolean;
	/** What the card held when it was refused. An edit to what a refusal is
	 * about answers it, so it is drawn only while that still stands. */
	asked?: Asked;
} | null;

/** The directory's wait refused it, and the button says so. The card keeps
 * `keeps` as its own answer. */
export interface Waits {
	readonly keeps: JoinError;
}

interface Asked {
	readonly address: string;
	readonly room: string;
	readonly nick: string;
}

/** Whether a refusal is still about what the card holds, and, for one that
 * answers a press to connect, whether the card still `connects`. */
export function stillAsked(error: NonNullable<JoinError>, now: Asked, connects = true): boolean {
	const { asked, field } = error;
	if (error.connecting && !connects) return false;
	if (asked === undefined || field === "nick") return true;
	if (field === "address") return asked.address === now.address;
	if (field === "room") return asked.room === now.room;
	return asked.address === now.address && asked.room === now.room && asked.nick === now.nick;
}

/** Whether a refusal arrives with nowhere on the card to stand, because the
 * sidebar's field changed what it was about while the join ran. A nickname is
 * refused for one room, so naming another moves it too. */
export function movedOn(error: NonNullable<JoinError>, asked: Asked, now: Asked): boolean {
	return !stillAsked({ ...error, asked, field: error.field === "nick" ? "form" : error.field }, now);
}
