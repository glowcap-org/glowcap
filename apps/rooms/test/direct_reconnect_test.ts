// A closed direct line offers its reconnect in two places: the banner at the
// top of the conversation and the composer's send slot. Its code is a chunk of
// its own, so neither draws the press until that loads, and the composer's
// send stands meanwhile. Both read one attempt, so a press in either shows as
// waiting in both, and a refusal says why in both: the banner and the
// composer's status line. A room's join pressed in the composer's send slot
// stays there, busy, until the join has run.
import "./support/match_media.ts";
import { createElement as h, isValidElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "./assert.ts";
import { fakeHandle } from "./support/managed_link.ts";
import { registrationId } from "./support/registration.ts";
import type { RoomsBrowserController } from "../web/ui/controller/browser.ts";
import type { RoomsSessionController } from "../web/ui/controller/session.ts";
import type { DmConv } from "../web/ui/conversation.ts";
import { dirId } from "../web/ui/directory.ts";
import type { DirectAttempt } from "../web/ui/panes/DirectReconnectPlaces.tsx";

const { PageProjection } = await import("../web/ui/store/projection.ts");
const { put } = await import("../web/ui/store/convs.ts");
const { openDir, setDmable } = await import("../web/ui/store/dirs.ts");
const { RoomsProjectionProvider } = await import("../web/ui/hooks.ts");
const { RoomsBrowserProvider } = await import("../web/ui/controller/browser.ts");
const { RoomsSessionProvider } = await import("../web/ui/controller/session.ts");
const { DirectReconnect, useDirectAttempt } = await import(
	"../web/ui/panes/DirectReconnectPlaces.tsx"
);
const { loadDirectReconnect } = await import("../web/ui/chunks.ts");

const home = dirId("127.0.0.1:1");
const peer = registrationId(1);
const conv: DmConv = {
	type: "dm",
	id: "alice",
	persistId: "dm-alice",
	key: "dm:alice",
	dir: home,
	peerRegistrationId: peer,
	line: "closed",
};
const refusal = "The directory did not answer.";

/** The banner, the composer's send slot, and its status line over one page,
 * with the composer's press held where the test reads it once the chunk is
 * in. */
function page(session: RoomsSessionController) {
	let direct = conv;
	const projection = new PageProjection();
	openDir(projection, home, "127.0.0.1:1");
	setDmable(projection, home, "alice", peer, true);
	projection.set({ managedAccess: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	// Server rendering reads the page's state as its initial snapshot.
	projection.api.getInitialState = projection.api.getState;
	put(projection, direct);
	const held: { press: (() => void) | null } = { press: null };
	const send = h("button", { id: "sendBtn", type: "submit" });
	let chunk: Awaited<ReturnType<typeof loadDirectReconnect>> | null = null;
	// What the composer's slot draws once the chunk is in, read for its press.
	function Press() {
		const attempt = useDirectAttempt(direct);
		const control = chunk == null ? null : chunk.DirectReconnectView({ conv: direct, attempt, send: null });
		if (isValidElement<{ attempt: DirectAttempt }>(control)) held.press = control.props.attempt.reconnect;
		return null;
	}
	// The composer's status line.
	function Status() {
		return h("p", { id: "status" }, useDirectAttempt(direct).why);
	}
	const draw = (): string => {
		const current = projection.get().convs.get(conv.key);
		if (current?.type !== "dm") throw new Error("direct conversation missing");
		direct = current;
		return renderToStaticMarkup(
			h(
				RoomsProjectionProvider,
				{ value: projection },
				h(
					RoomsBrowserProvider,
					{ value: fakeHandle<RoomsBrowserController>({}) },
					h(
						RoomsSessionProvider,
						{ value: session },
						h(DirectReconnect, { conv: direct }),
						h(DirectReconnect, { conv: direct, send }),
						h(Status),
						h(Press),
					),
				),
			),
		);
	};
	const load = async () => {
		chunk = await loadDirectReconnect();
		// The places' own loads settle on the turn after this one.
		await new Promise((resolve) => setTimeout(resolve, 0));
	};
	const setLine = (line: DmConv["line"]) => {
		const current = projection.get().convs.get(direct.key);
		if (current?.type !== "dm") throw new Error("direct conversation missing");
		direct = { ...current, line };
		put(projection, direct);
	};
	return { draw, load, held, setLine, close: () => projection.dispose() };
}

/** The opening tag of the element `id` names in `html`. */
function tag(html: string, id: string): string {
	const at = html.indexOf(`id="${id}"`);
	assert(at >= 0, `${id} is drawn: ${html}`);
	return html.slice(html.lastIndexOf("<", at), html.indexOf(">", at));
}

/** The attributes on the opening tag of the element `id` names in `html`. */
function attributes(html: string, id: string): Map<string, string> {
	return new Map(
		[...tag(html, id).matchAll(/\s([\w-]+)(?:="([^"]*)")?/g)].map((match) => [match[1], match[2] ?? ""]),
	);
}

Deno.test("a reconnect pressed in the composer waits in the banner too, and its refusal is said in both", async () => {
	let settle: (said: string) => void = () => {};
	const session = fakeHandle<RoomsSessionController>({
		recoverDm: () =>
			new Promise<string>((resolve) => {
				settle = resolve;
			}),
	});
	const shown = page(session);
	try {
		const loading = shown.draw();
		assert(!loading.includes("dmReconnect"), `nothing is drawn before the chunk loads: ${loading}`);
		assert(loading.includes('id="sendBtn"'), "and the send stands in its slot meanwhile");
		await shown.load();
		const before = shown.draw();
		assert(!before.includes('id="sendBtn"'), "the press takes the send's place");
		assert(!tag(before, "dmReconnect").includes("disabled"), "the banner offers the press");
		assert(!tag(before, "dmReconnectSend").includes("disabled"), "and so does the composer");
		assert(shown.held.press != null, "the composer's slot holds the press");
		shown.held.press();
		const waiting = shown.draw();
		assert(tag(waiting, "dmReconnectSend").includes("disabled"), "the press waits where it was made");
		assert(tag(waiting, "dmReconnect").includes("disabled"), "and in the banner, which was not pressed");
		settle(refusal);
		await Promise.resolve();
		await Promise.resolve();
		const refused = shown.draw();
		assertEquals(refused.split(refusal).length, 3, `the refusal is said in both places: ${refused}`);
		assert(!tag(refused, "dmReconnect").includes("disabled"), "and both offer the press again");
		assert(!tag(refused, "dmReconnectSend").includes("disabled"), refused);
	} finally {
		shown.close();
	}
});

Deno.test("a reopened direct line retires its reconnect before the next closing", async () => {
	const first = Promise.withResolvers<string>();
	const second = Promise.withResolvers<string>();
	const replies = [first, second];
	const shown = page(fakeHandle<RoomsSessionController>({ recoverDm: () => replies.shift()!.promise }));
	try {
		shown.draw();
		await shown.load();
		shown.draw();
		assert(shown.held.press != null, "the closed line offers its reconnect");
		shown.held.press();
		shown.setLine("live");
		shown.setLine("closed");
		const closed = shown.draw();
		assert(!tag(closed, "dmReconnectSend").includes("disabled"), "the new closing can be reconnected");
		shown.held.press();
		first.resolve(refusal);
		await Promise.resolve();
		await Promise.resolve();
		const pending = shown.draw();
		assert(tag(pending, "dmReconnectSend").includes("disabled") && !pending.includes(refusal), pending);
		second.resolve("");
	} finally {
		shown.close();
	}
});

Deno.test("a room's join pressed in the composer stays there, busy, until the join has run", async () => {
	const { followStartedJoin, joinPressShown, JoinPress } = await import("../web/ui/panes/ComposerReconnect.tsx");
	const { composerJoining } = await import("../lib/text/controls.ts");
	// A join this composer did not start waits for its progress to show.
	assert(!joinPressShown(true, false, false), "a join started elsewhere does not flash a press");
	assert(joinPressShown(true, false, true), "a join pressed here keeps its press");
	// The press is held until its join is seen to run and to end.
	const pressed = { room: "#general", seen: false };
	assertEquals(followStartedJoin(pressed, "#general", false, false), pressed);
	const running = followStartedJoin(pressed, "#general", true, false);
	assertEquals(running, { room: "#general", seen: true });
	assertEquals(followStartedJoin(running, "#general", false, false), null);
	assertEquals(followStartedJoin(pressed, "#other", true, false), null, "another room's join was not pressed here");
	// A room that joins before its join is seen under way leaves no press behind.
	assertEquals(followStartedJoin(pressed, "#general", false, true), null, "a joined room drops the press");
	const press = (busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(
			h(JoinPress, {
				busy,
				disabled,
				started: true,
				field: { current: null },
				onPress: () => {},
				children: composerJoining,
			}),
		);
	const waiting = press(true, true);
	const held = attributes(waiting, "roomReconnect");
	assertEquals(held.get("type"), "button", waiting);
	assertEquals(held.get("disabled"), "", `the press waits for its join: ${waiting}`);
	assert(waiting.includes(composerJoining), waiting);
	const offered = press(false, false);
	assert(!attributes(offered, "roomReconnect").has("disabled"), `a press at rest is offered: ${offered}`);
});
