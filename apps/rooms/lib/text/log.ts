// What the log draws for a line that is not plain words: an action somebody
// did, a notice somebody sent quietly, and the reports the slash commands say
// back into the conversation they ran in.

/** The local calendar day the log uses for headings and grouped notices. */
export function dayKey(at: number): string {
	const date = new Date(at);
	return date.getFullYear() + "-" + date.getMonth() + "-" + date.getDate();
}

/** A `/me` line, drawn as an action instead of speech. */
export function logActionLine(from: string, text: string): string {
	return `✻ ${from} ${text}`;
}

/** A `/notice` line, drawn the way IRC clients draw one: the author stays and
 * the notification goes. */
export function logNoticeLine(from: string, text: string): string {
	return `-${from}- ${text}`;
}

/** The opening line of `/help`, above the commands this conversation holds. */
export const helpYouCanUse = "You can use:";

/** One row of the `/directories` report. */
export function directoryReportLine(
	name: string,
	connected: boolean,
	nick: string,
	standing: string,
	rooms: number,
	joined: readonly string[],
	locator: string,
): string {
	const you = nick === "" ? "no name yet" : `you: ${nick}`;
	const where = standing === "" ? "here" : `away: ${standing}`;
	const inRooms = joined.length === 0 ? "in none of them" : `in ${joined.join(" ")}`;
	const advertised = `${rooms} ${rooms === 1 ? "room" : "rooms"} advertised`;
	return `${name}${connected ? "" : " (not connected)"}: ${you}, ${where}, ${advertised}, ${inRooms}\n  ${locator}`;
}

/** One row of the `/list` report. */
export function roomListLine(name: string, count: number | null): string {
	if (count === null) return `#${name}: occupancy unknown`;
	return `#${name}: ${count} ${count === 1 ? "person" : "people"}`;
}

/** The `/whois` answer: where they are, and whether a direct message reaches
 * them. */
export function whoisLine(name: string, here: string, reachable: boolean, introduction: string): string {
	return `${name}: ${here}, ${reachable ? "reachable for a direct message" : "not reachable directly"}${
		introduction ? `\n${introduction}` : ""
	}`;
}

/** What was requested in the thread. The turn or session shows the result. */
export function logActLine(
	from: string,
	verb: "stop" | "answer" | "set",
	setting: { name: string; value: string } | null = null,
	prepare = false,
): string {
	if (verb === "stop") return `${from} asked to stop the turn`;
	if (verb === "answer") return `${from} posted an answer`;
	if (prepare) return `${from} requested session setup`;
	return setting == null
		? `${from} asked to change a setting`
		: `${from} asked to set ${setting.name} to ${setting.value}`;
}

/** A setting that is on or off, as an act line says its value. */
export const logSettingToggled = (on: boolean) => on ? "on" : "off";
