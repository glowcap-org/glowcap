// One controlled composer viewer: submitted work and editable input have
// separate owners, so tests can settle either side in any order.
import "../../support/match_media.ts";
import { assert } from "../../assert.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import { fakeHandle, ownerEntry, unread } from "../../support/managed_link.ts";
import { heldRoom, snapshot } from "../../support/managed_viewer.ts";
import { reloadLosesWork } from "../../../web/ui/store/build_reload.ts";
import type { RoomsManagedWorkspace } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { ManagedDrafts } from "../../../web/ui/session/managed/lines/drafts.ts";
import type { ManagedTyping } from "../../../web/ui/session/managed/lines/typing.ts";
import type { ManagedActions } from "../../../web/ui/session/managed/actions.ts";
import type { Committed } from "../../../web/ui/session/managed/changes/committed.ts";
import type { ManagedRoomsSession, Sending } from "../../../web/ui/session/managed/session.ts";
import type { ManagedOperation } from "../../../web/ui/session/managed/changes/operation.ts";
import type { CommandPowers } from "../../../web/ui/commands/commands.ts";
import type { PowersIn } from "../../../web/ui/commands/types.ts";
import { CompletedLine, type LineResult } from "../../../web/ui/session/managed/lines/completed_line.ts";
export const store = await import("../../../web/ui/store.ts");
const { RoomsPage } = await import("../../../web/ui/page.ts");
const { dirId } = await import("../../../web/ui/rooms/directory.ts");
const { managedComposer } = await import("../../../web/ui/session/managed/lines/composer.ts");
export const tick = async () => {
	for (let i = 0; i < 24; i++) await Promise.resolve();
};
export function fixture(powers: Partial<CommandPowers> = {}, result?: unknown) {
	const page = new RoomsPage();
	const directory = dirId("directory");
	store.openDir(page.projection, directory, "directory");
	const first = store.ensureRoom(page.projection, directory, "first", { persistId: "first" });
	const second = store.ensureRoom(page.projection, directory, "second", { persistId: "second" });
	store.setRoomMembership(page.projection, first.key, { state: "joined" });
	store.switchTo(page.projection, first.key);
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
	const session: ManagedRoomsSession = fakeHandle<ManagedRoomsSession>({
		pending: [],
		effects: fakeHandle<ManagedRoomsSession["effects"]>({ reserve() {} }),
		drafts: fakeHandle<ManagedDrafts>({
			failure: () => undefined,
			stage: (id: string, text: string) => {
				drafts.push([id, text]);
				shared.set(id, text);
			},
			shown: (id: string) => shared.get(id) ?? "",
			flush: () => Promise.resolve(),
			sync() {},
		}),
		typing: fakeHandle<ManagedTyping>({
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
			} as unknown as ManagedOperation);
		},
		execute: <T>(
			_id: string,
			prepare: () => Promise<ManagedOperation>,
			complete: (op: ManagedOperation, after: Committed) => Promise<T>,
		) => prepare().then((operation) => complete(operation, after)),
		// As the real session's `press` does, over the `execute` and `command` the
		// test has in place when the press runs.
		press: <T>(
			id: string,
			prepare: (sending: Sending) => Promise<ManagedOperation>,
			then: (command: ManagedOperation, after: Committed) => Promise<T>,
		) => session.execute(
			id,
			() => prepare({ command: (...args) => session.command(...args), perform: unread("perform") }),
			then,
		),
		finish() {},
		openings: fakeHandle<ManagedRoomsSession["openings"]>({ keepsPage: () => () => false }),
		actions: fakeHandle<ManagedActions>({
			acquireLine: async (_id: string, op: ManagedOperation) => {
				const result = await op.result();
				acquisitions++;
				return new CompletedLine(result as LineResult | null);
			},
		}),
	});
	let powersIn: PowersIn = () => ({ you: () => "ada", standingHere: () => "", ...powers }) as CommandPowers;
	const actions = managedComposer(page, session, (conv, keepsPage) => powersIn(conv, keepsPage));
	/** Replace what commands act with. */
	const commanding = (next: PowersIn) => {
		powersIn = next;
	};
	/** Replace what runs a press's change and its completion. */
	const executing = (
		run: (
			id: string,
			prepare: () => Promise<ManagedOperation>,
			complete: (op: ManagedOperation, after: Committed) => Promise<unknown>,
		) => Promise<unknown>,
	) => Object.assign(session, { execute: run });
	const close = () => {
		for (const row of [...page.projection.get().convs.values()]) store.forgetConv(page.projection, row.key);
	};
	/** Type `text` in the open conversation, with `files` picked beside it, and press Enter. */
	const submit = (text: string, ...files: File[]) => {
		actions.setDraft(text);
		if (files.length > 0) store.addDraftFiles(page.projection, files);
		actions.send();
	};
	return {
		submit,
		page,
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
	const room = store.getConv(f.page.projection, f.first.key);
	assert(room?.type === "room", "the fixture's room");
	store.put(f.page.projection, { ...room, grants: new Set(["files"]) });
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
		return fakeHandle<ManagedOperation>({ result: () => prepared.result() });
	};
	return { f, uploads, onto, answers };
}
export const lines = (f: Fixture) =>
	store.historyOf(f.page.projection, f.first.key).flatMap((item) => item.kind === "chat" ? [item] : []);
export const losesWork = (f: Fixture) => reloadLosesWork({ projection: f.page.projection, managedSession: null });
