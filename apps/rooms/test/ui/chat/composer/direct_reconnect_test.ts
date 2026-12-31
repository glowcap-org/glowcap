// A direct line that has ended offers its reconnect in the composer's send slot,
// which says why there is no press or why the last one was refused. A room's join
// pressed in that slot stays there, busy, until the join has run.
import { dirId } from "../../../../web/ui/rust/directory_id.ts";
import "../../../support/match_media.ts";
import { createElement as h, isValidElement, type ReactNode } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { attributes, pressState } from "../../../support/markup.ts";
import { registrationId } from "../../../support/registration.ts";
import { directDirectoryAway, directPeerUnavailable } from "../../../../lib/text/direct_reconnect.ts";
import type { AppActs } from "../../../../web/ui/state/app_acts.ts";
import type { SessionActs } from "../../../../web/ui/session/acts.ts";
import type { DmConv } from "../../../../web/ui/state/chat/conversation.ts";
import { type SessionPhase } from "../../../../web/ui/state/rooms/directory.ts";

const { RoomsStore } = await import("../../../../web/ui/state/store.ts");
const { put } = await import("../../../../web/ui/state/chat/convs.ts");
const { openDir, patchDir, setDmable } = await import("../../../../web/ui/state/rooms/dirs.ts");
const { RoomsStoreProvider } = await import("../../../../web/ui/state/use_state.ts");
const { AppActsProvider } = await import("../../../../web/ui/state/app_acts.ts");
const { SessionActsProvider } = await import("../../../../web/ui/session/acts.ts");
const { useComposerReconnect } = await import("../../../../web/ui/chat/composer/ComposerReconnect.tsx");
const { WritingProvider } = await import("../../../../web/ui/chat/writing.tsx");

const home = dirId("127.0.0.1:1");
const peer = registrationId(1);
const conv: DmConv = {
	type: "dm",
	id: "alice",
	persistId: "dm-alice",
	key: "dm:alice",
	dir: home,
	peerRegistrationId: peer,
	nick: "ada",
	line: { state: "closed" },
};
const refusal = "The directory did not answer.";

/** The composer's send slot and its reason over one page, with the press held
 * where the test reads it. */
function page(acts: SessionActs) {
	let direct = conv;
	const store = new RoomsStore();
	openDir(store, home, "127.0.0.1:1");
	patchDir(store, home, { session: "connected" });
	setDmable(store, home, "alice", peer, true);
	store.set({ access: { status: "active", effective: { permissions: ["interactWorkspace"] } } });
	// Server rendering reads the page's state as its initial snapshot.
	store.api.getInitialState = store.api.getState;
	put(store, direct);
	const held: { press: (() => void) | null } = { press: null };
	function Slot() {
		const slot: { press: ReactNode; why: string } = useComposerReconnect(direct, { current: null });
		held.press = isValidElement<{ onPress: () => void }>(slot.press) ? slot.press.props.onPress : null;
		return h("div", null, slot.press, h("p", null, slot.why));
	}
	const draw = (): string => {
		const current = store.get().convs.get(conv.key);
		if (current?.type !== "dm") throw new Error("direct conversation missing");
		direct = current;
		return renderToStaticMarkup(
			h(
				RoomsStoreProvider,
				{ value: store },
				h(
					AppActsProvider,
					{ value: fakeHandle<AppActs>({}) },
					h(
						SessionActsProvider,
						{ value: acts },
						h(WritingProvider, { conv: direct }, h(Slot)),
					),
				),
			),
		);
	};
	const setLine = (line: DmConv["line"]) => {
		const current = store.get().convs.get(direct.key);
		if (current?.type !== "dm") throw new Error("direct conversation missing");
		direct = { ...current, line };
		put(store, direct);
	};
	const setDirectory = (session: SessionPhase, overdue = false) => patchDir(store, home, { session, overdue });
	return { draw, held, setLine, setDirectory, close: () => store.dispose() };
}

Deno.test("a reconnect waits where it was pressed, says why it was refused, and is offered again", async () => {
	let settle: (said: string) => void = () => {};
	const acts = fakeHandle<SessionActs>({
		recoverDm: () =>
			new Promise<string>((resolve) => {
				settle = resolve;
			}),
	});
	const shown = page(acts);
	try {
		assertEquals(pressState(shown.draw(), "dmReconnect"), "offered");
		assert(shown.held.press != null, "the composer's slot holds the press");
		shown.held.press();
		assertEquals(pressState(shown.draw(), "dmReconnect"), "busy", "the press waits");
		shown.setDirectory("reconnecting");
		assertEquals(pressState(shown.draw(), "dmReconnect"), "busy", "a press waits for its directory to come back");
		shown.setDirectory("connected");
		settle(refusal);
		await Promise.resolve();
		await Promise.resolve();
		const refused = shown.draw();
		assert(refused.includes(refusal), refused);
		assertEquals(pressState(refused, "dmReconnect"), "offered", "and the press is offered again");
	} finally {
		shown.close();
	}
});

Deno.test("a closed line whose directory dropped says so, and not that the person has gone", () => {
	const shown = page(fakeHandle<SessionActs>({}));
	try {
		shown.setDirectory("reconnecting");
		const dropped = shown.draw();
		assert(
			/<button[^>]*id="dmReconnect"[^>]*aria-disabled="true"/.test(dropped),
			`the press still works: ${dropped}`,
		);
		assert(!dropped.includes(directDirectoryAway), `a drop was described before it lasted: ${dropped}`);
		shown.setDirectory("reconnecting", true);
		const away = shown.draw();
		assert(!away.includes("dmReconnect"), `a dropped directory still offered the press: ${away}`);
		assert(away.includes(directDirectoryAway) && !away.includes(directPeerUnavailable), away);
	} finally {
		shown.close();
	}
});

Deno.test("a reopened direct line retires its reconnect before the next closing", async () => {
	const first = Promise.withResolvers<string>();
	const second = Promise.withResolvers<string>();
	const replies = [first, second];
	const shown = page(fakeHandle<SessionActs>({ recoverDm: () => replies.shift()!.promise }));
	try {
		shown.draw();
		assert(shown.held.press != null, "the closed line offers its reconnect");
		shown.held.press();
		shown.setLine({ state: "live" });
		shown.setLine({ state: "closed" });
		const closed = shown.draw();
		assertEquals(pressState(closed, "dmReconnect"), "offered", "the new closing can be reconnected");
		shown.held.press();
		first.resolve(refusal);
		await Promise.resolve();
		await Promise.resolve();
		const pending = shown.draw();
		assert(pressState(pending, "dmReconnect") === "busy" && !pending.includes(refusal), pending);
		second.resolve("");
	} finally {
		shown.close();
	}
});

Deno.test("a room's join pressed in the composer stays there, busy, until the join has run", async () => {
	const { ComposerPress, followStartedJoin } = await import("../../../../web/ui/chat/composer/ComposerReconnect.tsx");
	const { composerJoining } = await import("../../../../lib/text/controls.ts");
	// The press is held until its join is seen to run and to end.
	const pressed = { room: "#general", issue: "ended", seen: false };
	assertEquals(followStartedJoin(pressed, "#general", false, false, "ended"), pressed);
	const running = followStartedJoin(pressed, "#general", true, false, "ended");
	assertEquals(running, { room: "#general", issue: "ended", seen: true });
	assertEquals(followStartedJoin(running, "#general", false, false, "ended"), null);
	assertEquals(
		followStartedJoin(pressed, "#general", false, false, "nobody can say"),
		null,
		"a join that ended between two reports leaves the press free",
	);
	assertEquals(
		followStartedJoin(pressed, "#other", true, false, "ended"),
		null,
		"another room's join was not pressed here",
	);
	// A room that joins before its join is seen under way leaves no press behind.
	assertEquals(followStartedJoin(pressed, "#general", false, true, "ended"), null, "a joined room drops the press");
	const press = (busy: boolean) =>
		renderToStaticMarkup(
			h(ComposerPress, {
				id: "roomReconnect",
				busy,
				field: { current: null },
				onPress: () => {},
				children: composerJoining,
			}),
		);
	const waiting = press(true);
	assertEquals(attributes(waiting, "roomReconnect").get("type"), "button", waiting);
	assertEquals(pressState(waiting, "roomReconnect"), "busy", `the press waits for its join: ${waiting}`);
	assert(waiting.includes(composerJoining), waiting);
	assertEquals(pressState(press(false), "roomReconnect"), "offered", "a press at rest is offered");
});
