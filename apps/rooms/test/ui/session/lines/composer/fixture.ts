// One controlled composer viewer: submitted work and editable input have
// separate owners, so tests can settle either side in any order.
import "../../../../support/match_media.ts";
import { assert } from "../../../../support/assert.ts";
import { RoomsError } from "../../../../../lib/error_codes.ts";
import { fakeHandle, ownerEntry, unread } from "../../../../support/attached_link.ts";
import { heldRoom, snapshot } from "../../../../support/viewer.ts";
import { reloadLosesWork } from "../../../../../web/ui/state/view/build_reload.ts";
import type { RoomsManagedWorkspace } from "../../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { SessionDrafts } from "../../../../../web/ui/session/lines/drafts.ts";
import type { SessionTyping } from "../../../../../web/ui/session/lines/typing.ts";
import type { SessionRequests } from "../../../../../web/ui/session/requests.ts";
import type { Committed } from "../../../../../web/ui/session/changes/committed.ts";
import type { RoomsSession, Sending } from "../../../../../web/ui/session/session.ts";
import type { SessionOperation } from "../../../../../web/ui/session/changes/operation.ts";
import type { CommandPowers, PowersIn } from "../../../../../web/ui/state/commands/types.ts";
import { CompletedLine, type LineResult } from "../../../../../web/ui/session/lines/completed_line.ts";
export const state = await import("../../../../../web/ui/state/all.ts");
const { RoomsTab } = await import("../../../../../web/ui/session/tab.ts");
const { dirId } = await import("../../../../../web/ui/rust/directory_id.ts");
const { composerActs } = await import("../../../../../web/ui/session/lines/composer_acts.ts");
export const tick = async () => {
	for (let i = 0; i < 24; i++) await Promise.resolve();
};
export function fixture(powers: Partial<CommandPowers> = {}, result?: unknown) {
	const tab = new RoomsTab();
	const directory = dirId("directory");
	state.openDir(tab.store, directory, "directory");
	const first = state.ensureRoom(tab.store, directory, "first", { persistId: "first" });
	const second = state.ensureRoom(tab.store, directory, "second", { persistId: "second" });
	state.setRoomMembership(tab.store, first.key, { state: "joined" });
	state.switchTo(tab.store, first.key);
	const completion = Promise.withResolvers<void>();
	const drafts: [string, string][] = [];
	/** The words the session keeps, by draft. A test writes here as another tab. */
	const shared = new Map<string, string>();
	const commands: [string, string[]][] = [];
	const linesLeft: string[] = [];
	const linesSettled: [string, boolean | null][] = [];
	const linesLanded: string[] = [];
	let acquisitions = 0;
	// What a press learns once its change is committed, over this fixture.
	const after = ownerEntry({}).committed;
	const session: RoomsSession = fakeHandle<RoomsSession>({
		pending: [],
		effects: fakeHandle<RoomsSession["effects"]>({ reserve() {} }),
		drafts: fakeHandle<SessionDrafts>({
			failure: () => undefined,
			stage: (id: string, text: string) => {
				drafts.push([id, text]);
				shared.set(id, text);
			},
			shown: (id: string) => shared.get(id) ?? "",
			flush: () => Promise.resolve(),
			sync() {},
		}),
		typing: fakeHandle<SessionTyping>({
			lineLeft: (id: string) => linesLeft.push(id),
			forget: (id: string) => linesSettled.push([id, null]),
			lineLanded: (id: string) => {
				linesLanded.push(id);
				return Promise.resolve();
			},
			lineSettled: (id: string, landed: boolean) => {
				linesSettled.push([id, landed]);
				return Promise.resolve();
			},
		}),
		command: (verb: string, args: string[]) => {
			commands.push([verb, args]);
			return Promise.resolve({
				result: () => result == null ? completion.promise : completion.promise.then(() => result),
			} as unknown as SessionOperation);
		},
		execute: <T>(
			_id: string,
			prepare: () => Promise<SessionOperation>,
			complete: (op: SessionOperation, after: Committed) => Promise<T>,
		) => prepare().then((operation) => complete(operation, after)),
		// As the real session's `press` does, over the `execute` and `command` the
		// test has in place when the press runs.
		press: <T>(
			id: string,
			prepare: (sending: Sending) => Promise<SessionOperation>,
			then: (command: SessionOperation, after: Committed) => Promise<T>,
		) => session.execute(
			id,
			() => prepare({ command: (...args) => session.command(...args), perform: unread("perform") }),
			then,
		),
		finish() {},
		openings: fakeHandle<RoomsSession["openings"]>({ keepsPage: () => () => false, dismiss() {} }),
		requests: fakeHandle<SessionRequests>({
			acquireLine: async (_id: string, op: SessionOperation) => {
				const result = await op.result();
				acquisitions++;
				return new CompletedLine(result as LineResult | null);
			},
		}),
	});
	let powersIn: PowersIn = () => ({ you: () => "ada", standingHere: () => "", ...powers }) as CommandPowers;
	const actions = composerActs(tab, session, (conv, keepsPage) => powersIn(conv, keepsPage));
	/** Replace what commands act with. */
	const commanding = (next: PowersIn) => {
		powersIn = next;
	};
	/** Replace what runs a press's change and its completion. */
	const executing = (
		run: (
			id: string,
			prepare: () => Promise<SessionOperation>,
			complete: (op: SessionOperation, after: Committed) => Promise<unknown>,
		) => Promise<unknown>,
	) => Object.assign(session, { execute: run });
	const close = () => {
		for (const row of [...tab.store.get().convs.values()]) state.forgetConv(tab.store, row.key);
	};
	/** Type `text` in the open conversation, with `files` picked beside it, and press Enter. */
	const submit = (text: string, ...files: File[]) => {
		actions.setDraft(text);
		if (files.length > 0) state.addDraftFiles(tab.store, files);
		actions.send();
	};
	return {
		submit,
		tab,
		directory,
		first,
		second,
		session,
		executing,
		commanding,
		after,
		actions,
		completion,
		drafts,
		shared,
		commands,
		linesLeft,
		linesSettled,
		linesLanded,
		acquisitions: () => acquisitions,
		close,
		[Symbol.dispose]: close,
	};
}

/** A wait the session asks of messages. */
export const limited = (ms = 60_000) =>
	new RoomsError("rate-limited", `retry-after-ms=${ms}; scope=message; owner=session`);
export const settled = async () => {
	for (let i = 0; i < 5; i++) await tick();
};
export const plan = () => new File(["x"], "plan.txt", { type: "text/plain" });
export type Fixture = ReturnType<typeof fixture>;

/** A composer whose room takes files, the uploads it asked for, and the line
 * each one changes. */
export function posting() {
	const f = fixture();
	const room = state.getConv(f.tab.store, f.first.key);
	assert(room?.type === "room", "the fixture's room");
	state.put(f.tab.store, { ...room, grants: new Set(["files"]) });
	const current = snapshot();
	current.intent.conversations.push(heldRoom({ seat: "seat" }));
	Object.defineProperty(f.session, "current", { value: current });
	f.session.readNow = () => Promise.resolve(current);
	const uploads: { text: string; files: number; keep: number[] }[] = [];
	const onto: (string | null | undefined)[] = [];
	const answers: PromiseWithResolvers<void>[] = [];
	const workspace: Pick<RoomsManagedWorkspace, "prepareUpload"> = {
		prepareUpload: (_id, _revision, _conversation, text, _previews, sources, line, keep) => {
			uploads.push({ text, files: sources.length, keep: [...keep] });
			onto.push(line);
			for (const source of sources) source.free();
			const answer = Promise.withResolvers<void>();
			answers.push(answer);
			return Promise.resolve({ result: () => answer.promise });
		},
	};
	f.session.perform = async (_id, prepare) => {
		const prepared = await prepare(() => fakeHandle<RoomsManagedWorkspace>(workspace));
		return fakeHandle<SessionOperation>({ result: () => prepared.result() });
	};
	return { f, uploads, onto, answers };
}
export const lines = (f: Fixture) =>
	state.historyOf(f.tab.store, f.first.key).flatMap((item) => item.kind === "chat" ? [item] : []);
export const losesWork = (f: Fixture) => reloadLosesWork({ store: f.tab.store, session: null });
