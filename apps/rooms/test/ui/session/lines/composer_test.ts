// Composer gestures keep the originating draft through delayed admission and completion.
/// <reference lib="dom" />
import { heldRoom, snapshot as managedSnapshot } from "../../../support/viewer.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import type { RoomsManagedWorkspace } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { type SessionOperation, TerminalObservationError } from "../../../../web/ui/session/changes/operation.ts";
import { fixture, state, tick } from "./composer/fixture.ts";
import "./composer/recovery.ts";
import "./composer/ended.ts";
import "./composer/again.ts";
import "./composer/previews.ts";
import "./composer/interrupted.ts";
import "./composer/elsewhere.ts";
import "./composer/waits.ts";
import "./composer/unsent.ts";
import "./composer/in_doubt.ts";
import { fakeHandle } from "../../../support/attached_link.ts";
import { blocksOf } from "../../../../web/ui/content/log_blocks.ts";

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
			const item = state.historyOf(f.tab.store, f.first.key).find((row) => row.kind === "chat");
			assertEquals(item?.kind === "chat" ? [item.text, item.state] : null, ["pending line", "sending"]);
			state.switchTo(f.tab.store, f.second.key);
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
			const lines = state.historyOf(f.tab.store, f.first.key).filter((row) => row.kind === "chat");
			assertEquals(lines.length, 1);
			assertEquals(
				lines[0].state,
				outcome === "committed" ? undefined : outcome === "refused" ? "failed" : "unconfirmed",
			);
			if (outcome === "terminal") assertEquals(f.session.pending, []);
			assertEquals(state.draftFor(f.tab.store).text, "new conversation draft");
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
		const original = state.draftFor(f.tab.store).text;
		f.actions.send();
		await tick();
		state.switchTo(f.tab.store, f.second.key);
		f.actions.setDraft("later typing");
		reply.resolve("That link did not open a room: the peer did not answer");
		await tick();
		assertEquals(
			state.historyOf(f.tab.store, f.first.key).filter((row) => row.kind === "sys").map((row) => row.text),
			["That link did not open a room: the peer did not answer"],
		);
		assertEquals(state.draftFor(f.tab.store, f.first.key).text, original);
		assertEquals(state.draftFor(f.tab.store).text, "later typing");
		assertEquals(f.tab.store.get().toasts.length, 0);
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
			const original = state.draftFor(f.tab.store);
			f.actions.send();
			assertEquals(state.draftFor(f.tab.store).text, "");
			assertEquals(f.drafts.at(-1), ["first", ""]);
			if (outcome === "newer") f.actions.setDraft("@bo");
			if (outcome === "accepted") command.resolve(true);
			else command.reject(new Error("refused"));
			await tick();
			assertEquals(
				state.draftFor(f.tab.store).text,
				outcome === "accepted" ? "" : outcome === "newer" ? "@bo" : original.text,
			);
			if (outcome === "refused") assertEquals(state.draftFor(f.tab.store) === original, true);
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
		assertEquals(state.draftFor(f.tab.store).text, "");
		assertEquals(calls, 0);
		f.actions.setDraft("@bo");
		f.completion.resolve();
		await tick();
		assertEquals(calls, 1);
		assertEquals(state.draftFor(f.tab.store).text, "@bo");
		command.resolve(true);
		await tick();
		assertEquals(state.draftFor(f.tab.store).text, "@bo");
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
		assertEquals(state.draftFor(f.tab.store).text, "");
		await tick();
		assertEquals(calls, 0);
		saved.resolve();
		await tick();
		assertEquals(calls, 1);
		assertEquals(state.draftFor(f.tab.store).text, "");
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
			assertEquals(state.draftFor(f.tab.store, f.first.key).text, "");
			if (!newer) state.switchTo(f.tab.store, f.second.key);
			f.actions.setDraft("keep this");
			f.completion.resolve();
			await tick();
			assertEquals(f.acquisitions(), 1);
			assertEquals(state.draftFor(f.tab.store).text, "keep this");
			assertEquals(state.draftFor(f.tab.store, f.first.key).text, newer ? "keep this" : "");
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
		assertEquals(state.draftFor(f.tab.store).text, "");
		f.completion.resolve();
		await tick();
		await tick();
		assertEquals(f.commands.map(([, args]) => args[1]), ["first", "second"]);
		assertEquals(f.acquisitions(), 2);
		assertEquals(state.draftFor(f.tab.store).text, "");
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
		state.switchTo(f.tab.store, f.second.key);
		f.actions.setDraft("other draft");
		f.completion.reject(new Error("refused by the exact source"));
		await tick();
		assertEquals(state.draftFor(f.tab.store, f.first.key).text, "retained caption");
		assertEquals(state.draftFor(f.tab.store).text, "other draft");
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
		const store = f.tab.store;
		store.set({ server: { base: "http://rooms.example/", chosen: false, directory: null } });
		const key = state.draftKey(f.first.key);
		f.actions.setDraft("see https://example.com/a");
		const offered = state.draftFor(store, key).previews[0]!;
		state.startDraftPreview(store, key, offered.id);
		f.actions.send();
		await tick();
		f.completion.reject(new Error("refused by the exact source"));
		await tick();
		const restored = state.draftFor(store, key).previews[0];
		assertEquals([restored?.id, restored?.state], [offered.id, "fetching"]);
		assertEquals(state.startDraftPreview(store, key, offered.id)?.state, "fetching");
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
		assertEquals(state.draftFor(f.tab.store).text, "keep this");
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
		assertEquals(state.draftFor(f.tab.store).text, "");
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
		state.rememberLastSent(f.tab.store, f.first.key, "remembered");
		f.actions.setDraft("");
		assertEquals(f.actions.recallLastSent(), "remembered");
		assertEquals(f.drafts.at(-1), ["first", "remembered"]);
		const view = state.ensureDirectory(f.tab.store, f.directory);
		state.switchTo(f.tab.store, view.key);
		const writes = f.drafts.length;
		f.actions.setDraft("/help");
		assertEquals(state.draftFor(f.tab.store).text, "/help");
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
			fakeHandle<SessionOperation>({ result: () => Promise.resolve({ id: 7, line: null, history }) }),
		);
	try {
		f.actions.setDraft("direct message");
		f.actions.send();
		await tick();
		const item = state.historyOf(f.tab.store, f.first.key).find((row) => row.kind === "chat");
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
		current.intent.conversations.push(heldRoom({ seat: "seat" }));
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
			return fakeHandle<SessionOperation>({ result: () => prepared.result() });
		};
		try {
			const room = state.getConv(f.tab.store, f.first.key);
			if (room?.type !== "room") throw new Error("room fixture");
			state.put(f.tab.store, { ...room, grants: new Set(["files"]) });
			f.actions.setDraft("first text");
			f.actions.send();
			await tick();
			assertEquals(state.draftFor(f.tab.store).text, "");
			state.addDraftFiles(f.tab.store, [file]);
			f.actions.send();
			assertEquals(state.draftFor(f.tab.store).files, []);
			f.actions.setDraft("later typing");
			f.completion.resolve();
			for (let i = 0; i < 5; i++) await tick();
			assertEquals(upload, { conversation: "first", caption: "", sources: 1 });
			assertEquals(reserved, [["say", ["first"], true]], "its files hold a reload back");
			assertEquals(f.commands.map(([, args]) => args[1]), ["first text"]);
			assertEquals(state.draftFor(f.tab.store).text, "later typing");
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
	current.intent.conversations.push(heldRoom({ seat: "seat" }));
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
		return fakeHandle<SessionOperation>({ result: () => prepared.result() });
	};
	try {
		const room = state.getConv(f.tab.store, f.first.key);
		if (room?.type !== "room") throw new Error("room fixture");
		state.put(f.tab.store, { ...room, grants: new Set(["files"]) });
		const thread = state.draftKey(f.first.key, "t1");
		state.addDraftFiles(f.tab.store, [file], thread);
		assertEquals(state.draftFor(f.tab.store).files, [], "the conversation's own draft holds no file");
		f.actions.send("t1");
		assertEquals(state.draftFor(f.tab.store, thread).files, [], "the thread's draft gave up its file");
		f.completion.resolve();
		for (let i = 0; i < 5; i++) await tick();
		assertEquals(place, "in:t1", "the upload posts its line in the thread");
		const history = state.historyOf(f.tab.store, f.first.key);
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
		const kept = state.draftKey("first", "t1");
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
	f.session.requests.acquireLine = () => acquisition.promise;
	try {
		f.actions.setDraft("original post");
		f.actions.send();
		await tick();
		const original = state.historyOf(f.tab.store, f.first.key).find((row) => row.kind === "chat");
		assert(original != null, "the post is shown");
		state.setRoomMembership(f.tab.store, f.first.key, { state: "unavailable", issue: "ended" });
		state.setRoomMembership(f.tab.store, f.first.key, { state: "joined" });
		const newer = state.chatItem(f.tab.store, "ada", "new membership's post", true);
		state.deliver(f.tab.store, f.first.key, { ...newer, lineId: 7, held: true });
		f.completion.resolve();
		await tick();
		const lines = () => state.historyOf(f.tab.store, f.first.key).filter((row) => row.kind === "chat");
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
		const { editLine } = await import("../../../../web/ui/session/lines/edit.ts");
		const f = fixture();
		const original = state.chatItem(f.tab.store, "ada", "before", true);
		state.deliver(f.tab.store, f.first.key, { ...original, lineId: 7, held: true });
		const task = editLine(f.tab, f.session, f.first.key, original.id, "submitted")
			.then(() => "went through", (error: Error) => error.message);
		const line = () => {
			const shown = state.historyOf(f.tab.store, f.first.key).find((row) => row.id === original.id);
			assert(shown != null, "the line is shown");
			return shown;
		};
		try {
			const pending = line();
			assertEquals(pending.kind === "chat" && [pending.text, pending.pendingEdit?.text], ["before", "submitted"]);
			f.actions.setDraft("newer input");
			if (outcome === "newerAccepted") {
				state.updateItem(f.tab.store, f.first.key, original.id, { text: "newer accepted", edited: true });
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
			assertEquals(state.draftFor(f.tab.store).text, "newer input");
		} finally {
			f.close();
		}
	});
}
