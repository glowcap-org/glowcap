// The recovery card says what became of each change it showed that ended while
// it was open, and names the change, because the change's row is gone.
import { assert, assertEquals } from "../../assert.ts";
import { actVerdicts, type EndedSaid } from "../../../web/ui/session/managed/open_changes.ts";
import { type EndListener, type ReceiptVerdict, verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { recoveryLetGoSay } from "../../../lib/text/recovery.ts";
import { intentKind, intentWords, letGoReturns } from "../../../web/ui/session/managed/sent_words.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";

Deno.test("the recovery card names each change it showed that ended, and says nothing of one it never showed", async () => {
	let hear: EndListener = () => {};
	const said: [string, EndedSaid][] = [];
	const heard = actVerdicts({
		onEnded: (listener) => {
			hear = listener;
			return () => {};
		},
	}, (id, ended) => said.push([id, ended]));
	heard.show(
		[["busy", "Taking back a message"], ["quiet", "Changing a message in garden"]],
		(words) => `Sending “${words.text}”`,
	);
	// Finishing a change whose receipt left: the act's own refusal is the verdict.
	await heard.run("gone", "Sending “hi” in garden", () => {
		hear("gone", { verdict: "receipt-lost" });
		return Promise.reject(verdictRefusal("receipt-lost"));
	});
	await heard.run("expired", "Changing a message in garden", () => {
		hear("expired", { verdict: "result-expired" });
		return Promise.resolve();
	});
	// An act that failed, whose change settles later in the background.
	const failed = await heard.run(
		"busy",
		"Taking back a message",
		() => Promise.reject(new LocalRefusal("change-busy")),
	)
		.then(() => null, (error: unknown) => error);
	hear("busy", { verdict: "receipt-lost" });
	// A change that ends on its own, and one the card never showed.
	hear("quiet", { verdict: "result-expired" });
	hear("elsewhere", { verdict: "receipt-lost" });
	assert(LocalRefusal.is(failed, "change-busy"), "an act's other refusal stays on its row");
	assertEquals(said, [
		["gone", {
			words: "Sending “hi” in garden: Rooms couldn't confirm this, so it may not have gone through. " +
				"Look for it, and do it again if it is missing.",
			committed: false,
		}],
		["expired", {
			words:
				"Changing a message in garden: This change went through, but what it returned is no longer available.",
			committed: true,
		}],
		["busy", {
			words: "Taking back a message: Rooms couldn't confirm this, so it may not have gone through. " +
				"Look for it, and do it again if it is missing.",
			committed: false,
		}],
		["quiet", {
			words:
				"Changing a message in garden: This change went through, but what it returned is no longer available.",
			committed: true,
		}],
	]);
});

/** A send's request as the session keeps it: a line's words, or a post of
 * files with a caption. */
const say = (args: string[]) => ["send", 1, "say", ["garden", ...args]];
const post = (caption: string) => ({ upload: "post", operation: "send", base: 1, conversation: "garden", caption });

Deno.test("the let-go prompt says where a send's words end up only when they end up there", () => {
	const prompt = (ending: ReceiptVerdict, intent: unknown, saving = false) =>
		recoveryLetGoSay(ending, saving, letGoReturns(ending, intent), intentKind(intent));
	const back =
		"Its words stay in the conversation, marked not sent, and go back in the message box, after any message there.";
	const lost = "Rooms stops asking and won't send it again. " +
		"If it already went through, it stays done, and it shows as sent when the room's copy arrives.";
	const elsewhere = "Files come back only in the window that sent them.";
	const leave =
		"Its words go back in the message box, after any message there, and leave it if the room's copy arrives before you change them.";
	assertEquals(
		[
			prompt("not-sent", say(["the words", "[]"])),
			prompt("not-sent", post("the caption")),
			prompt("not-sent", say(["", "[]", "", "", `in:${"a".repeat(32)}`])),
			prompt("not-sent", say(["", "[]", "", "act"])),
			prompt("not-sent", { upload: { refile: 4 }, conversation: "garden", caption: "new words" }),
			prompt("receipt-lost", say(["the words", "[]"])),
			prompt("receipt-lost", post("the caption")),
			prompt("receipt-lost", { ...post("the caption"), files: [{}] }),
			prompt("not-sent", { ...post(""), files: [{}, {}] }),
			prompt("result-expired", say(["the words", "[]"])),
			prompt("result-expired", say(["the words", "[]"]), true),
		],
		[
			`It never went out. Rooms forgets it. ${back}`,
			`It never went out. Rooms forgets it. ${back}`,
			"It never went out. Rooms forgets it.",
			"It never went out. Rooms forgets it.",
			"It never went out. Rooms forgets it.",
			`${lost} ${leave}`,
			`${lost} ${leave}`,
			`${lost} ${leave.replace("Its words", "Its words and files")} ${elsewhere}`,
			`It never went out. Rooms forgets it. Its files go back in the message box, after any message there. ${elsewhere}`,
			"It went through, but what it returned won't be kept in this session. " +
			"A room, link, or access it made won't be held here.",
			"It went through and stays saved in the session. " +
			"Rooms stops trying to show it here until the page next reads the session.",
		],
	);
});

Deno.test("the let-go prompt names the room's copy only for a change the room copies", () => {
	const lost = (intent: unknown) => recoveryLetGoSay("receipt-lost", false, null, intentKind(intent));
	const command = (name: string, args: string[]) => ["send", 1, name, args];
	const stops = "Rooms stops asking and won't send it again.";
	const copied = (what: string) =>
		`${stops} If it already went through, it stays done, and ${what} when the room's copy arrives.`;
	assertEquals(
		[
			lost(command("editLine", ["garden", "4", "new words"])),
			lost(command("withdrawLine", ["garden", "4"])),
			lost({ upload: { refile: 4 }, conversation: "garden", caption: "new words" }),
			lost(command("setDraft", ["garden", "words"])),
			lost(command("setRoomStanding", ["garden", "away"])),
			lost(command("setDirectoryStanding", ["directory", "away"])),
			lost(command("acceptInvitation", ["invitation"])),
			lost(command("openManagedRoom", ["dir", "garden"])),
			lost(command("issueRoomModerator", ["garden"])),
			lost(undefined),
		],
		[
			copied("the message shows it"),
			copied("the message shows it"),
			copied("the message shows it"),
			`${stops} If it already went through, the session keeps the message it saved.`,
			`${stops} If it already went through, the status it set stays.`,
			`${stops} If it already went through, the status it set stays.`,
			`${stops} If it already went through, the session keeps the conversation it joined.`,
			`${stops} If it already went through, the session keeps the room it created.`,
			`${stops} If it already went through, it stays done.`,
			`${stops} If it already went through, it stays done.`,
		],
	);
	for (const said of [lost(command("setDraft", ["garden", "words"])), lost(command("setStanding", ["away"]))]) {
		assert(!said.includes("room's copy"), said);
	}
});

Deno.test("a send's words read from its request keep their thread, and an act, a change, or no words read as none", () => {
	const thread = "b".repeat(32);
	assertEquals(
		[
			intentWords(say(["the words", "[]"])),
			intentWords(say(["a reply", "[]", "", "", `in:${thread}`])),
			intentWords({ ...post("the caption"), place: `in:${thread}` }),
			intentWords(say(["", "[]", "", "act", `in:${thread}`])),
			intentWords(say(["words with an act", "[]", "", "act"])),
			intentWords(say(["", "[]"])),
			intentWords(["send", 1, "editLine", ["garden", "4", "new words"]]),
		],
		[
			{ conversation: "garden", text: "the words" },
			{ conversation: "garden", text: "a reply", place: { kind: "in", word: thread } },
			{ conversation: "garden", text: "the caption", place: { kind: "in", word: thread } },
			undefined,
			undefined,
			undefined,
			undefined,
		],
	);
});
