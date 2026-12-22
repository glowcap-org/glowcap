// Composer gestures keep the originating draft through delayed admission and completion.
/// <reference lib="dom" />
import { snapshot as managedSnapshot } from "../support/managed_viewer.ts";
import { assert, assertEquals } from "../assert.ts";
import type { RoomsManagedWorkspace } from "../../../../zig-out/wasm/rooms/rooms_browser.js";
import { type ManagedOperation, TerminalObservationError } from "../../web/ui/session/managed/operation.ts";
import { fixture, store, tick } from "./managed_composer/fixture.ts";
import "./managed_composer/recovery.ts";
import "./managed_composer/ended.ts";
import "./managed_composer/again.ts";
import "./managed_composer/previews.ts";
import "./managed_composer/interrupted.ts";
import "./managed_composer/elsewhere.ts";
import "./managed_composer/waits.ts";
import "./managed_composer/unsent.ts";
import "./managed_composer/in_doubt.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { blocksOf } from "../../web/ui/log_blocks.ts";

for (const outcome of ["committed", "refused", "unknown", "terminal"] as const) {
	Deno.test(`managed send remains visible across pending admission and ${outcome} completion`, async () => {
		const f = fixture();
		try {
			if (outcome === "unknown") {
				f.executing(async (id, prepare, complete) => {
					(f.session.pending as string[]).push(id);
					await complete(await prepare(), f.after);
				});
			}
			f.actions.setDraft("pending line");
			f.actions.send();
			await tick();
			const item = store.historyOf(f.page.projection, f.first.key).find((row) => row.kind === "chat");
			assertEquals(item?.kind === "chat" ? [item.text, item.state] : null, ["pending line", "sending"]);
			store.switchTo(f.page.projection, f.second.key);
			f.actions.setDraft("new conversation draft");
			if (outcome === "committed") f.completion.resolve();
			else {
				f.completion.reject(
					outcome === "terminal"
						? new TerminalObservationError("the original observation ended without delivery evidence")
						: new Error("original operation interrupted"),
				);
			}
			await tick();
			const lines = store.historyOf(f.page.projection, f.first.key).filter((row) => row.kind === "chat");
			assertEquals(lines.length, 1);
			assertEquals(
				lines[0].state,
				outcome === "committed" ? undefined : outcome === "refused" ? "failed" : "unconfirmed",
			);
			if (outcome === "terminal") assertEquals([f.session.pending, lines[0].retryable], [[], false]);
			assertEquals(store.activeDraft(f.page.projection).text, "new conversation draft");
			assertEquals(f.commands.length, 1);
		} finally {
			f.close();
		}
	});
}

Deno.test("delayed command refusal stays in the originating conversation and restores its draft", async () => {
	const reply = Promise.withResolvers<string | null>();
	const f = fixture({ joinLink: () => reply.promise });
	try {
		f.actions.setDraft("/join ocapn://127.0.0.1%3A1234.tcp/s/room/garden");
		const original = store.activeDraft(f.page.projection).text;
		f.actions.send();
		await tick();
		store.switchTo(f.page.projection, f.second.key);
		f.actions.setDraft("later typing");
		reply.resolve("That link did not open a room: the peer did not answer");
		await tick();
		assertEquals(
			store.historyOf(f.page.projection, f.first.key).filter((row) => row.kind === "sys").map((row) => row.text),
			["That link did not open a room: the peer did not answer"],
		);
		assertEquals(store.draftFor(f.page.projection, f.first.key).text, original);
		assertEquals(store.activeDraft(f.page.projection).text, "later typing");
		assertEquals(f.page.projection.get().toasts.length, 0);
		assertEquals(f.linesLeft, [], "a command is not a line, so its typing stop is still owed");
	} finally {
		f.close();
	}
});

for (const outcome of ["accepted", "refused", "newer"] as const) {
	Deno.test(`managed submitted command clears immediately and preserves ${outcome} draft ownership`, async () => {
		const command = Promise.withResolvers<boolean>();
		const f = fixture({ unignore: () => command.promise, say: () => {} });
		try {
			f.actions.setDraft("/unignore ada");
			const original = store.activeDraft(f.page.projection);
			f.actions.send();
			assertEquals(store.activeDraft(f.page.projection).text, "");
			assertEquals(f.drafts.at(-1), ["first", ""]);
			if (outcome === "newer") f.actions.setDraft("@bo");
			if (outcome === "accepted") command.resolve(true);
			else command.reject(new Error("refused"));
			await tick();
			assertEquals(
				store.activeDraft(f.page.projection).text,
				outcome === "accepted" ? "" : outcome === "newer" ? "@bo" : original.text,
			);
			if (outcome === "refused") assertEquals(store.activeDraft(f.page.projection) === original, true);
		} finally {
			f.close();
		}
	});
}

Deno.test("queued command clears at submission, executes in order and preserves later typing", async () => {
	const command = Promise.withResolvers<boolean>();
	let calls = 0;
	const f = fixture({
		unignore: () => {
			calls++;
			return command.promise;
		},
		say: () => {},
	});
	try {
		f.actions.setDraft("earlier chat");
		f.actions.send();
		await tick();
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		assertEquals(store.activeDraft(f.page.projection).text, "");
		assertEquals(calls, 0);
		f.actions.setDraft("@bo");
		f.completion.resolve();
		await tick();
		assertEquals(calls, 1);
		assertEquals(store.activeDraft(f.page.projection).text, "@bo");
		command.resolve(true);
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "@bo");
	} finally {
		f.close();
	}
});

Deno.test("command waits for its draft clear admission before mutating the workspace", async () => {
	const saved = Promise.withResolvers<void>();
	let calls = 0;
	const f = fixture({
		unignore: () => {
			calls++;
			return true;
		},
		say: () => {},
	});
	try {
		f.session.drafts.flush = () => saved.promise;
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		assertEquals(store.activeDraft(f.page.projection).text, "");
		await tick();
		assertEquals(calls, 0);
		saved.resolve();
		await tick();
		assertEquals(calls, 1);
		assertEquals(store.activeDraft(f.page.projection).text, "");
	} finally {
		f.close();
	}
});

for (const newer of [false, true]) {
	Deno.test(`managed send commitment preserves ${newer ? "a newer draft" : "another conversation's draft"}`, async () => {
		const f = fixture();
		try {
			f.actions.setDraft("submitted");
			f.actions.send();
			await tick();
			assertEquals(f.commands[0].slice(0, 1), ["say"]);
			assertEquals(store.draftFor(f.page.projection, f.first.key).text, "");
			if (!newer) store.switchTo(f.page.projection, f.second.key);
			f.actions.setDraft("keep this");
			f.completion.resolve();
			await tick();
			assertEquals(f.acquisitions(), 1);
			assertEquals(store.activeDraft(f.page.projection).text, "keep this");
			assertEquals(store.draftFor(f.page.projection, f.first.key).text, newer ? "keep this" : "");
		} finally {
			f.close();
		}
	});
}

Deno.test("managed composer retains the next submitted draft while the previous effect is settling", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("first");
		f.actions.send();
		await tick();
		f.actions.setDraft("second");
		f.actions.send();
		f.actions.send();
		assertEquals(f.commands.length, 1);
		assertEquals(store.activeDraft(f.page.projection).text, "");
		f.completion.resolve();
		await tick();
		await tick();
		assertEquals(f.commands.map(([, args]) => args[1]), ["first", "second"]);
		assertEquals(f.acquisitions(), 2);
		assertEquals(store.activeDraft(f.page.projection).text, "");
		assertEquals(
			[f.linesLeft, f.linesSettled],
			[["first", "first"], [["first", true], ["first", true]]],
			"typing waited for each line and heard each one land",
		);
	} finally {
		f.close();
	}
});

Deno.test("managed refused send preserves the complete original draft", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("retained caption");
		f.actions.send();
		await tick();
		store.switchTo(f.page.projection, f.second.key);
		f.actions.setDraft("other draft");
		f.completion.reject(new Error("refused by the exact source"));
		await tick();
		assertEquals(store.draftFor(f.page.projection, f.first.key).text, "retained caption");
		assertEquals(store.activeDraft(f.page.projection).text, "other draft");
		assertEquals(f.acquisitions(), 0);
		assertEquals(
			[f.linesLeft, f.linesSettled],
			[["first"], [["first", false]]],
			"typing waited for the line and hears the room refused it",
		);
	} finally {
		f.close();
	}
});

Deno.test("a refused send restores a preview that was fetching, and starting it succeeds", async () => {
	const f = fixture();
	try {
		const projection = f.page.projection;
		projection.set({ server: { base: "http://rooms.example/", chosen: false, directory: null } });
		const key = store.draftKey(f.first.key);
		f.actions.setDraft("see https://example.com/a");
		const offered = store.draftFor(projection, key).previews[0]!;
		store.startDraftPreview(projection, key, offered.id);
		f.actions.send();
		await tick();
		f.completion.reject(new Error("refused by the exact source"));
		await tick();
		const restored = store.draftFor(projection, key).previews[0];
		assertEquals([restored?.id, restored?.state], [offered.id, "fetching"]);
		assertEquals(store.startDraftPreview(projection, key, offered.id)?.state, "fetching");
	} finally {
		f.close();
	}
});

Deno.test("typing after a queued submission preserves both the send and the newer draft", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("first");
		f.actions.send();
		await tick();
		f.actions.setDraft("queued");
		f.actions.send();
		f.actions.setDraft("keep this");
		assertEquals(f.linesLeft, ["first"], "a line queued behind another has not left yet");
		f.completion.resolve();
		await tick();
		await tick();
		assertEquals(f.commands.map(([, args]) => args[1]), ["first", "queued"]);
		assertEquals(store.activeDraft(f.page.projection).text, "keep this");
		assertEquals(
			[f.linesLeft, f.linesSettled],
			[["first", "first"], [["first", true], ["first", true]]],
			"typing waits for one line at a time, from when each leaves and not from when it queued",
		);
	} finally {
		f.close();
	}
});

Deno.test("managed acknowledgement followed by draft-save refusal cannot resend the message", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("one delivery");
		f.actions.send();
		await tick();
		f.session.drafts.flush = () => Promise.reject(new Error("storage unavailable"));
		f.completion.resolve();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "");
		f.actions.send();
		await tick();
		assertEquals(f.commands.length, 1);
		assertEquals(f.acquisitions(), 1);
	} finally {
		f.close();
	}
});

Deno.test("managed mention and recall stage exact text; directory drafts stay in this tab", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("hello");
		f.actions.mention("bo");
		assertEquals(f.drafts.at(-1), ["first", "hello @bo "]);
		store.rememberLastSent(f.page.projection, f.first.key, "remembered");
		f.actions.setDraft("");
		assertEquals(f.actions.recallLastSent(), "remembered");
		assertEquals(f.drafts.at(-1), ["first", "remembered"]);
		const view = store.ensureDirectory(f.page.projection, f.directory);
		store.switchTo(f.page.projection, view.key);
		const writes = f.drafts.length;
		f.actions.setDraft("/help");
		assertEquals(store.activeDraft(f.page.projection).text, "/help");
		assertEquals(f.drafts.length, writes);
		await tick();
	} finally {
		f.close();
	}
});

Deno.test("managed composer preserves committed archive identity without claiming line authority", async () => {
	const f = fixture();
	const history = { source: "direct-archive", generation: "first", id: "7" };
	f.session.command = () =>
		Promise.resolve(
			fakeHandle<ManagedOperation>({ result: () => Promise.resolve({ id: 7, line: null, history }) }),
		);
	try {
		f.actions.setDraft("direct message");
		f.actions.send();
		await tick();
		const item = store.historyOf(f.page.projection, f.first.key).find((row) => row.kind === "chat");
		assertEquals(item?.kind === "chat" ? [item.history, item.lineId, item.held, item.state] : null, [
			history,
			undefined,
			false,
			undefined,
		]);
	} finally {
		f.close();
	}
});

for (const refused of [false, true]) {
	Deno.test(`a file ${refused ? "the room refuses" : "submitted"} behind pending text owns its sources and leaves later typing intact`, async () => {
		const f = fixture();
		const file = new File(["queued bytes"], "queued.txt", { type: "text/plain" });
		let upload: unknown;
		const current = managedSnapshot();
		current.intent.conversations.push({
			kind: "room",
			id: "first",
			directory: "directory",
			name: "first",
			access: null,
			seat: "seat",
			control: null,
			reconnect: "manual",
			standing: null,
			draft: "",
		});
		const reserved: unknown[] = [];
		Object.defineProperty(f.session, "current", { value: current });
		Object.defineProperty(f.session, "effects", {
			value: { reserve: (...args: unknown[]) => reserved.push(args.slice(1)) },
		});
		f.session.readNow = () => Promise.resolve(current);
		const workspace: Pick<RoomsManagedWorkspace, "prepareUpload"> = {
			prepareUpload: (_id, _revision, conversation, caption, _previews, sources) => {
				upload = { conversation, caption, sources: sources.length };
				// The real Wasm conversion consumes these wrappers. The fixture owns
				// that conversion boundary and releases the sources it observes.
				for (const source of sources) source.free();
				if (refused) return Promise.reject(new Error("the room refused the upload"));
				return Promise.resolve({ result: () => Promise.resolve() });
			},
		};
		f.session.perform = async (_id, prepare) => {
			const prepared = await prepare(() => fakeHandle<RoomsManagedWorkspace>(workspace));
			return fakeHandle<ManagedOperation>({ result: () => prepared.result() });
		};
		try {
			const room = store.getConv(f.page.projection, f.first.key);
			if (room?.type !== "room") throw new Error("room fixture");
			store.put(f.page.projection, { ...room, grants: new Set(["files"]) });
			f.actions.setDraft("first text");
			f.actions.send();
			await tick();
			assertEquals(store.activeDraft(f.page.projection).text, "");
			store.addDraftFiles(f.page.projection, [file]);
			f.actions.send();
			assertEquals(store.activeDraft(f.page.projection).files, []);
			f.actions.setDraft("later typing");
			f.completion.resolve();
			for (let i = 0; i < 5; i++) await tick();
			assertEquals(upload, { conversation: "first", caption: "", sources: 1 });
			assertEquals(reserved, [["say", ["first"], true]], "its files hold a reload back");
			assertEquals(f.commands.map(([, args]) => args[1]), ["first text"]);
			assertEquals(store.activeDraft(f.page.projection).text, "later typing");
			// The text line is its own typing stop. The file line waits on its
			// upload, so its stop is sent apart from it, and typing hears of the
			// line when it lands because it ends what the member typed meanwhile.
			assertEquals(
				[f.linesLeft, f.linesSettled, f.linesLanded],
				[["first"], [["first", true]], refused ? [] : ["first"]],
			);
		} finally {
			f.close();
		}
	});
}

Deno.test("a file attached in the session's composer posts on a thread line and draws in the thread, not the main chat", async () => {
	const f = fixture();
	const file = new File(["thread bytes"], "thread.txt", { type: "text/plain" });
	let place: unknown = null;
	const current = managedSnapshot();
	current.intent.conversations.push({
		kind: "room",
		id: "first",
		directory: "directory",
		name: "first",
		access: null,
		seat: "seat",
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "",
	});
	Object.defineProperty(f.session, "current", { value: current });
	Object.defineProperty(f.session, "effects", { value: { reserve: () => {} } });
	f.session.readNow = () => Promise.resolve(current);
	const workspace: Pick<RoomsManagedWorkspace, "prepareUpload"> = {
		prepareUpload: (_id, _revision, _conversation, _caption, _previews, sources, _line, _keep, at) => {
			place = at;
			for (const source of sources) source.free();
			return Promise.resolve({ result: () => Promise.resolve() });
		},
	};
	f.session.perform = async (_id, prepare) => {
		const prepared = await prepare(() => fakeHandle<RoomsManagedWorkspace>(workspace));
		return fakeHandle<ManagedOperation>({ result: () => prepared.result() });
	};
	try {
		const room = store.getConv(f.page.projection, f.first.key);
		if (room?.type !== "room") throw new Error("room fixture");
		store.put(f.page.projection, { ...room, grants: new Set(["files"]) });
		const thread = store.draftKey(f.first.key, "t1");
		store.addDraftFiles(f.page.projection, [file], thread);
		assertEquals(store.activeDraft(f.page.projection).files, [], "the conversation's own draft holds no file");
		f.actions.send("t1");
		assertEquals(store.draftFor(f.page.projection, thread).files, [], "the thread's draft gave up its file");
		f.completion.resolve();
		for (let i = 0; i < 5; i++) await tick();
		assertEquals(place, "in:t1", "the upload posts its line in the thread");
		const history = store.historyOf(f.page.projection, f.first.key);
		const line = history.find((row) => row.kind === "chat");
		assertEquals(line?.kind === "chat" ? [line.place, line.attachments?.length] : null, [
			{ kind: "in", word: "t1" },
			1,
		]);
		assert(!JSON.stringify(blocksOf(history, null, new Set())).includes('"group"'), "the main chat leaves it out");
		const shown = blocksOf(history, null, new Set(), {
			shows: (row) => row.kind === "chat" && row.place?.kind === "in",
		});
		assert(JSON.stringify(shown).includes('"group"'), "the thread draws it");
	} finally {
		f.close();
	}
});

Deno.test("the session keeps a room thread's draft under the thread's key, and a thread line leaves the room's typing", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("in the thread", "t1");
		f.actions.send("t1");
		await tick();
		const kept = store.draftKey("first", "t1");
		assertEquals(f.drafts, [[kept, "in the thread"], [kept, ""]]);
		assertEquals(f.linesLeft, [], "a thread line ended the room's typing");
		f.completion.resolve();
		await tick();
	} finally {
		f.close();
	}
});

Deno.test("a delayed send receipt cannot name a replacement membership's line before acquisition", async () => {
	const f = fixture({}, { id: 7, line: "original-result" });
	const acquisition = Promise.withResolvers<never>();
	f.session.actions.acquireLine = () => acquisition.promise;
	try {
		f.actions.setDraft("original post");
		f.actions.send();
		await tick();
		const original = store.historyOf(f.page.projection, f.first.key).find((row) => row.kind === "chat");
		assert(original != null, "the post is shown");
		store.setRoomMembership(f.page.projection, f.first.key, "unavailable", "ended");
		store.setRoomMembership(f.page.projection, f.first.key, "joined", "");
		const newer = store.chatItem(f.page.projection, "ada", "new membership's post", true);
		store.deliver(f.page.projection, f.first.key, { ...newer, lineId: 7, held: true });
		f.completion.resolve();
		await tick();
		const lines = () => store.historyOf(f.page.projection, f.first.key).filter((row) => row.kind === "chat");
		assertEquals(lines().map((row) => [row.id, row.text, row.lineId]), [
			[original.id, "original post", undefined],
			[newer.id, "new membership's post", 7],
		]);
		acquisition.reject(new Error("original line membership was replaced"));
		await tick();
		assertEquals(lines().map((row) => [row.id, row.text, row.lineId]), [
			[original.id, "original post", undefined],
			[newer.id, "new membership's post", 7],
		]);
	} finally {
		acquisition.reject(new Error("test closed"));
		await tick();
		f.close();
	}
});

for (const outcome of ["commit", "refuse", "newerAccepted"] as const) {
	Deno.test(`optimistic line edit preserves accepted content and newer input: ${outcome}`, async () => {
		const { editLine } = await import("../../web/ui/session/managed/edit.ts");
		const f = fixture();
		const original = store.chatItem(f.page.projection, "ada", "before", true);
		store.deliver(f.page.projection, f.first.key, { ...original, lineId: 7, held: true });
		const task = editLine(f.page, f.session, f.first.key, original.id, "submitted")
			.then(() => "went through", (error: Error) => error.message);
		const line = () => {
			const shown = store.historyOf(f.page.projection, f.first.key).find((row) => row.id === original.id);
			assert(shown != null, "the line is shown");
			return shown;
		};
		try {
			const pending = line();
			assertEquals(pending.kind === "chat" && [pending.text, pending.pendingEdit?.text], ["before", "submitted"]);
			f.actions.setDraft("newer input");
			if (outcome === "newerAccepted") {
				store.updateItem(f.page.projection, f.first.key, original.id, { text: "newer accepted", edited: true });
			}
			if (outcome === "refuse") f.completion.reject(new Error("refused"));
			else f.completion.resolve();
			assertEquals(await task, outcome === "refuse" ? "refused" : "went through");
			const settled = line();
			assertEquals(settled.kind === "chat" && [settled.text, settled.pendingEdit, !!settled.editFailure], [
				outcome === "refuse" ? "before" : outcome === "commit" ? "submitted" : "newer accepted",
				undefined,
				outcome === "refuse",
			]);
			assertEquals(store.activeDraft(f.page.projection).text, "newer input");
		} finally {
			f.close();
		}
	});
}
