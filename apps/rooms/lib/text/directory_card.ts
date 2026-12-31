// What a directory's card says of leaving, and of the connection's own acts. It
// loads with the card's body. The facts a room's card shares are in
// `directory_facts.ts`.

export function directoryDirectCount(lines: number): string {
	return lines === 1 ? "1 direct message" : `${lines} direct messages`;
}
export const directoryNothingOpen = "Nothing is open on it.";
export function directoryThisCloses(what: string): string {
	return `This closes ${what}.`;
}
export const directoryAnd = " and ";
export function directoryLeaveAsk(name: string): string {
	return `Leave ${name}?`;
}
export const directoryLeaveNameGoesBack = "You give up your nickname on this directory. Someone else can claim it.";
export const directoryLeaveDeletesRooms =
	"Rooms you’re alone in here will be deleted with their messages. If somebody just lost their connection, a room waits a few minutes for them first.";
export const directoryLeavePrivateRooms = "You’ll need a link or a new invitation to return to a private room.";
export const directoryLeaveInvitations = "Invitations you haven’t answered go too.";
export const directoryLeaveCommit = "Leave";
export const directoryRetrying = "Retrying…";
export const directoryRetry = "Retry connection";
export const directoryRetryStop = "Stop retrying";
export const directoryLeaveDoor = "Leave this directory…";
export const directoryGrantedNameNote =
	"A directory grants your name only while you’re connected, and only on that directory.";
