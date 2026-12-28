// Directory operators review host-authored changes before requesting a repair.
import { opsPageDeployment } from "./ops_catalog.ts";

export const deploymentLead =
	"The rooms and bots this host is set up to run, what has changed since, and the repairs an operator can approve.";
const rooms = "glowcap apps rooms deployment";
const configure = `${rooms} configure --dir "$PWD"`;
export const deployment = {
	title: opsPageDeployment,
	report: "the deployment report",
	withdraw: "Withdraw approval",
	stopping: "An operator can withdraw the approval before the next change. Work already in progress can finish.",
	verified: "The host verified the requested changes.",
	cancel: "Cancel",
	unconfirmed: "The host did not confirm this repair. Review the latest check before trying again.",
	host: "Only the host administrator can apply this stop.",
	toPlan: "Show the step that prints the plan",
	waiting: "Waiting for the host to accept the request.",
	alreadyFinished: "The host finished and verified the repair before it could be withdrawn.",
	withdrawing: "Waiting for the host to confirm withdrawal.",
	unknown: "No acknowledgment. Check the next report before retrying.",
	malformed: "The report isn’t in a form this page reads.",
	lost: "Rooms couldn’t read a report. Any results below are from the last check.",
	lostFirst: "Rooms couldn’t read a report. It keeps asking.",
	empty:
		"This directory has no report. After the host saves a change, it returns with the controller’s next check. If no controller is running, ask the host administrator to connect one.",
	expired: "Rooms checked the deployment again. Review the latest changes before approving.",
	interrupted: "The report stopped updating, so this review closed. Review the changes again once it is back.",
	stale: "Last known state. Ask the host administrator to check the controller.",
	checked: (when: string) => `Last checked ${when}`,
	on: (day: string, time: string) => `${day} at ${time}`,
	noReport: "No report",
	notUpdating: "Not updating",
	repairing: "Repair approved",
	problems: (count: number) => count === 1 ? "1 needs attention" : `${count} need attention`,
	toReview: (count: number) => `${count} to review`,
	approved: "Approved repair",
	attention: "Needs attention",
	changes: "Changes to review",
	lookOnly: "Repairs here need an operator’s approval.",
	lookOnlyProblems: "Acting on these takes an operator or the host administrator.",
	affected: (count: number) => count === 1 ? "1 item depends on this" : `${count} items depend on this`,
	reviewAll: (count: number) => `Review all ${count}`,
	reviewFor: (action: string, name: string) => `${action}: ${name}`,
	botScope: (count: number) =>
		(count === 1
			? "This repair can stop the bot, update its session and join rooms."
			: "This repair can stop the bots, update their sessions and join rooms.") +
		" Operator links require separate approval.",
	savedManager: (manager: string) => `The saved configuration names ${manager} as manager.`,
	asSaved: (current: number, total: number) =>
		current < total ? `${current} of ${total} as saved` : total === 1 ? "As saved" : "All as saved",
	roomLine: (manager: string, members: number) =>
		`Managed by ${manager}, ` +
		(members === 0 ? "no planned members" : members === 1 ? "1 planned member" : `${members} planned members`),
	botLine: (harness: string, permission: string, project: string | null) =>
		`${harness} with ${permission} permission` + (project === null ? "" : ` in ${project}`),
	unlooked: (count: number, total: number) =>
		count < total ? `${count} of ${total} not checked yet` : "Not checked yet",
	receives: "Directory access",
	waitingOn: (names: string[]) => "Waiting on " + names.join(", "),
	source: "View configuration JSON",
	approve: "Approve",
	review: "Review",
	saved: "Saved configuration",
	change: "Change the configuration",
	changeWhere:
		"From this page, an operator can restore what is saved. To save something different, the host administrator runs these commands on the host, in one terminal, from the deployment directory.",
	copyCommand: (command: string) => `Copy ${command}`,
	changeGuide: {
		text: "Open the configuration guide",
		href: "https://github.com/glowcap-org/glowcap/blob/main/apps/rooms/web/deploy/configure.md",
	},
	changeSteps: [
		{
			say: "Copy the saved configuration and note its version.",
			note:
				"If it asks to overwrite target.json and someone needs the edit in that file, say no, move the file aside and run this again. If validate reports an error, this version cannot read the saved file. If there is no baseline.json, nothing is saved yet. The configuration guide covers both.",
			command:
				`cp -i baseline.json target.json && generation=$(${rooms} validate < target.json | cut -d '"' -f 4)`,
		},
		{
			say: "Edit target.json, then save it with this command.",
			note:
				"Nothing running changes yet. The host refuses it if someone saved another version after you copied yours. If so, move your edit aside, repeat the first step and make your changes in the new copy.",
			command: `${configure} --register target.json --if-current "$generation"`,
		},
		{
			say: "To stop or remove a bot, or if no controller is running, print the plan.",
			note:
				"If there is something to apply and nothing is blocked, it ends with the command that applies the whole plan. Any other change appears on this page after the controller’s next check, for an operator to review.",
			command: configure,
		},
	],
	thisChange: "this change",
	changesTo: (name: string) => `the changes to ${name}`,
	theseChanges: (count: number) => `these ${count} changes`,
	confirm: (changes: string) => `Approve ${changes}? Messages and unrelated memberships stay in place.`,
	settings: "Saved settings",
	shared: "Shared session",
	sessions: "Bot sessions needing attention",
	botSession: (name: string) => `Session for ${name}`,
	prepare:
		"Preparing a session can stop the bot to update its files. Use Bots to start it after its rooms are ready.",
	rooms: "Rooms",
	bots: "Bots",
	stopped: "Keep stopped",
	removed: "Permanent removal",
	omission: "If omitted",
	managed: "Plan permanent removal",
	unmanaged: "Leave in place",
	omitted: "This managed bot is missing from the target. On the host, review removal or use --unmanage to keep it.",
	absent: "Absent",
	offline: "Offline",
	removal: "The host must approve the plan to leave rooms, revoke issued access and delete this bot’s local data.",
	forget: "The bot is gone. The host administrator can apply the plan to clear its management record.",
	removalDone: "The local bot is gone. Independently issued access and backups can still exist.",
	access: "Session access",
	botControl: "The operator link covers all of this bot’s turns.",
	operation: "Save this directory permission in the named session.",
	membership: "Join this room using the named session.",
	memberships: "Room memberships",
	session: "The shared session uses this nickname in the directory.",
	policy: "Privacy",
	manager: "Manager",
	members: "Planned members",
	noMembers: "None selected",
	membershipScope: "Changing the member list won’t remove anyone who already joined.",
	namedMembers: "Named session keys",
	membershipRule: "Membership rule",
	allSessions: "Shared session and all bots marked running",
	runningBots: (project?: string, harness?: string) =>
		"Bots marked running" + (project ? ` in project ${project}` : "") + (harness ? ` using ${harness}` : ""),
	operators: "Operators",
	noOperators: "None",
	key: "Bot key",
	admission: "May be invited",
	agent: "Agent",
	permission: "Permission",
	model: "Default model",
	effort: "Default effort",
	project: "Working copy",
	noProject: "None",
	dm: "No rooms",
	stop: "Keep this bot offline. Applying this setting preserves its data.",
	states: {
		blocked: "Blocked",
		unknown: "Unconfirmed",
		waiting: "Waiting",
		modified: "Change pending",
		reconciled: "Ready",
		unchecked: "Unchecked",
		reconciling: "In progress",
		removal: "Removal needs host review",
	},
};
