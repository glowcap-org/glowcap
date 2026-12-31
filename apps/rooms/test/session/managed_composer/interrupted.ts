// Changing a line, or a command the page writes for the reader, takes the
// composer from what they had there and gives it back.
import { assert, assertEquals } from "../../assert.ts";
import { fixture, limited, lines, settled, store, tick } from "./fixture.ts";
import { reloadLosesWork } from "../../../web/ui/store/build_reload.ts";
import { WorkspaceConflict } from "../../../web/ui/session/managed/changes/operation.ts";

type Fixture = ReturnType<typeof fixture>;
const picked = () => new File(["x"], "plan.txt");
const held = (f: Fixture) => {
	const { text, files, changing } = store.draftFor(f.page.projection);
	return [text, files.length, changing];
};
function posted(f: Fixture, text: string, lineId: number): number {
	const line = store.chatItem(f.page.projection, "ada", text, true);
	store.deliver(f.page.projection, f.first.key, { ...line, lineId, held: true });
	return line.id;
}
function writing(f: Fixture, text: string): void {
	f.actions.setDraft(text);
	store.addDraftFiles(f.page.projection, [picked()]);
}

for (const kind of ["edit", "refile", "command"] as const) {
	for (const ending of ["backed out", "sent"] as const) {
		Deno.test(`a draft with a file comes back after a ${kind} is ${ending}`, async () => {
			using f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
			const line = posted(f, "said earlier", 7);
			writing(f, "half written");
			if (kind === "edit") store.startChange(f.page.projection, line, "said earlier");
			else if (kind === "refile") store.startRefile(f.page.projection, line, "said earlier", []);
			else f.actions.startCommand("/unignore ada");
			assertEquals(held(f)[1], 0, "the file is not sent with it");
			assert(
				reloadLosesWork({ projection: f.page.projection, managedSession: null }),
				"a reload would drop it",
			);
			if (ending === "backed out") f.actions.resumeDraft();
			else {
				// Only the page's own upload stands between a refile and its answer.
				if (kind === "refile") {
					f.executing(async (_id, _prepare, complete) =>
						await complete(await f.session.command("refile", []), f.after)
					);
				}
				f.actions.send();
				f.completion.resolve();
				await tick();
			}
			assertEquals(held(f), ["half written", 1, undefined]);
			assertEquals(f.drafts.at(-1), [f.first.persistId, "half written"], "and the session keeps its words");
		});
	}
}

Deno.test("a command started while changing a line is sent as a command, and the change comes back", async () => {
	const ran: string[] = [];
	using f = fixture({
		unignore: (name) => {
			ran.push(name);
			return Promise.resolve(true);
		},
		say: () => {},
	});
	const line = posted(f, "said earlier", 7);
	store.startChange(f.page.projection, line, "said earlier");
	f.actions.setDraft("said better");
	f.actions.startCommand("/unignore ada");
	f.actions.send();
	await tick();
	assertEquals([ran, f.commands.length], [["ada"], 0], "the line is not changed to the command");
	assertEquals(held(f), ["said better", 0, line]);
});

Deno.test("a refused command comes back over the draft it interrupted", async () => {
	using f = fixture({ unignore: () => Promise.reject(new Error("refused")), say: () => {} });
	f.actions.setDraft("half written");
	f.actions.startCommand("/unignore ada");
	f.actions.send();
	await tick();
	assertEquals(held(f)[0], "/unignore ada");
	f.actions.resumeDraft();
	assertEquals(held(f)[0], "half written");
});

Deno.test("only words of the reader's are set aside, and pressing Edit again keeps the change", () => {
	using f = fixture();
	const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
	f.actions.setDraft("half written");
	store.startChange(f.page.projection, one, "one");
	store.startChange(f.page.projection, two, "two");
	f.actions.setDraft("two, changed");
	store.startChange(f.page.projection, two, "two");
	assertEquals(held(f)[0], "two, changed");
	f.actions.resumeDraft();
	assertEquals(held(f), ["half written", 0, undefined], "the untouched change to the first line is not kept");
});

Deno.test("a change set aside comes forward when its line is edited again, and does not return after it", async () => {
	using f = fixture();
	const { projection } = f.page;
	const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
	f.actions.setDraft("half written");
	store.startChange(projection, one, "one");
	f.actions.setDraft("one, begun");
	store.startChange(projection, two, "two");
	f.actions.setDraft("two, begun");
	store.startChange(projection, one, "one");
	assertEquals(held(f), ["one, begun", 0, one]);
	f.actions.setDraft("one, changed");
	f.actions.send();
	f.completion.resolve();
	await tick();
	assertEquals(held(f), ["two, begun", 0, two]);
	f.actions.resumeDraft();
	assertEquals(held(f), ["half written", 0, undefined]);
});

Deno.test("a change being sent that comes forward leaves once it lands", async () => {
	using f = fixture();
	const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
	store.startChange(f.page.projection, one, "one");
	f.submit("one, changed");
	await tick();
	store.startChange(f.page.projection, two, "two");
	f.actions.setDraft("two, begun");
	store.startChange(f.page.projection, one, "one");
	assertEquals(held(f)[0], "one, changed");
	f.completion.resolve();
	await tick();
	assertEquals(held(f), ["two, begun", 0, two]);
});

Deno.test("a change that lands under a later one never comes back", async () => {
	using f = fixture();
	const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
	f.actions.setDraft("half written");
	store.startChange(f.page.projection, one, "one");
	f.submit("one, changed");
	await tick();
	store.startChange(f.page.projection, two, "two");
	f.completion.resolve();
	await tick();
	f.actions.resumeDraft();
	assertEquals(held(f), ["half written", 0, undefined]);
});

Deno.test("a reload asks for a withdrawn line's words until the session keeps them", () => {
	using f = fixture();
	const { projection } = f.page;
	const loses = () => reloadLosesWork({ projection, managedSession: null });
	const line = posted(f, "said earlier", 7);
	store.startChange(projection, line, "said earlier");
	f.actions.setDraft("said better");
	store.updateItem(projection, f.first.key, line, { withdrawn: true });
	assertEquals([held(f)[0], f.drafts, loses()], ["said better", [], true]);
	f.actions.setDraft("said better still");
	assertEquals([f.drafts.at(-1)?.[1], loses()], ["said better still", false]);
});

Deno.test("a reload asks for a command typed where no session keeps drafts", () => {
	using f = fixture();
	const { projection } = f.page;
	const loses = () => reloadLosesWork({ projection, managedSession: null });
	f.actions.setDraft("kept by the session");
	assertEquals(loses(), false);
	store.switchTo(projection, store.ensureDirectory(projection, f.directory).key);
	f.actions.setDraft("/msg bob a long note");
	assertEquals(loses(), true);
	f.actions.setDraft("");
	assertEquals(loses(), false);
});

Deno.test("a command runs over a draft another tab has rewritten", async () => {
	const ran: string[] = [];
	using f = fixture({
		unignore: (name) => {
			ran.push(name);
			return Promise.resolve(true);
		},
		say: () => {},
	});
	f.actions.setDraft("half written");
	f.session.drafts.flush = () => Promise.reject(new WorkspaceConflict());
	f.actions.startCommand("/unignore ada");
	f.actions.send();
	await tick();
	assertEquals([ran, held(f)], [["ada"], ["half written", 0, undefined]]);
});

for (const ending of ["backed out", "sent"] as const) {
	Deno.test(`words left by a withdrawn line come back once a command over them is ${ending}`, async () => {
		using f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
		const { projection } = f.page;
		const line = posted(f, "said earlier", 7);
		store.startChange(projection, line, "said earlier");
		f.actions.setDraft("said better");
		f.actions.startCommand("/unignore ada");
		store.updateItem(projection, f.first.key, line, { withdrawn: true });
		if (ending === "backed out") f.actions.resumeDraft();
		else f.actions.send();
		await tick();
		assertEquals(held(f), ["said better", 0, undefined]);
		assertEquals(f.drafts.at(-1), [f.first.persistId, "said better"], "and the session keeps them");
		assertEquals(reloadLosesWork({ projection, managedSession: null }), false);
	});
}

Deno.test("a change nobody touched goes with its line when that is withdrawn", () => {
	using f = fixture();
	const { projection } = f.page;
	const line = posted(f, "said earlier", 7);
	store.startChange(projection, line, "said earlier");
	assertEquals(held(f), ["said earlier", 0, line]);
	store.updateItem(projection, f.first.key, line, { withdrawn: true });
	assertEquals(held(f), ["", 0, undefined], "Enter has nothing to post again");
});

Deno.test("a change whose line is withdrawn keeps its words and the draft under them", () => {
	using f = fixture();
	const { projection } = f.page;
	const line = posted(f, "said earlier", 7);
	f.actions.setDraft("half written");
	store.startChange(projection, line, "said earlier");
	f.actions.setDraft("said better");
	store.updateItem(projection, f.first.key, line, { withdrawn: true });
	assertEquals(held(f), ["said better", 0, undefined]);
	f.actions.resumeDraft();
	assertEquals(held(f), ["half written", 0, undefined]);
});

for (const kind of ["edit", "command"] as const) {
	for (const ending of ["backed out", "sent"] as const) {
		for (const elsewhere of ["", "half written, and more"]) {
			const change = elsewhere === "" ? "sent" : "rewritten";
			Deno.test(`a draft ${change} in another tab is not undone when a ${kind} here is ${ending}`, async () => {
				using f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
				const line = posted(f, "said earlier", 7);
				f.actions.setDraft("half written");
				if (kind === "edit") {
					store.startChange(f.page.projection, line, "said earlier");
					f.actions.setDraft("said better");
				} else f.actions.startCommand("/unignore ada");
				assertEquals(f.drafts.map(([, text]) => text), ["half written"], "other tabs keep the draft");
				f.shared.set(f.first.persistId, elsewhere);
				if (ending === "backed out") f.actions.resumeDraft();
				else {
					f.actions.send();
					f.completion.resolve();
					await tick();
				}
				assertEquals(held(f), [elsewhere, 0, undefined]);
				assertEquals([f.shared.get(f.first.persistId), f.drafts.length], [elsewhere, 1]);
			});
		}
	}
}

for (const refusal of [limited(), new Error("nope")]) {
	const kind = refusal.message === "nope" ? "refused" : "met with a wait";
	for (const [typed, more] of [[false, false], [false, true], [true, false]]) {
		const how = more ? "after more was typed" : "while it is sent";
		Deno.test(`a change put away ${how}, then ${kind}, ${typed ? "is said on its line" : "comes back"}`, async () => {
			using f = fixture();
			const line = posted(f, "said earlier", 7);
			f.actions.setDraft("half written");
			store.startChange(f.page.projection, line, "said earlier");
			f.submit("said better");
			await settled();
			if (more) f.actions.setDraft("said better!");
			f.actions.resumeDraft();
			if (typed) f.actions.setDraft("half written, and more");
			f.completion.reject(refusal);
			await settled();
			assertEquals(held(f), typed ? ["half written, and more", 0, undefined] : ["said better", 0, line]);
			const [posting] = lines(f);
			assertEquals(posting.text, "said earlier");
			assertEquals(posting.editFailure != null, typed || kind === "refused");
			if (typed) return;
			f.actions.resumeDraft();
			assertEquals(held(f), ["half written", 0, undefined], "their own draft is still under it");
		});
	}
}

Deno.test("a change to a message's files, put away and refused, is said on its line alone", async () => {
	using f = fixture();
	const { projection } = f.page;
	const line = posted(f, "said earlier", 7);
	store.startRefile(projection, line, "said earlier", []);
	f.actions.setDraft("said better");
	f.executing(async () => await f.completion.promise);
	f.actions.send();
	await settled();
	f.actions.resumeDraft();
	f.actions.setDraft("something new");
	f.completion.reject(new Error("nope"));
	await settled();
	assertEquals(held(f), ["something new", 0, undefined]);
	assertEquals(lines(f)[0].editFailure != null, true);
	assertEquals(projection.get().toasts, [], "and not in a notice too");
});

Deno.test("a reload asks for words written over a draft, and not for a line only opened to change", () => {
	using f = fixture();
	const { projection } = f.page;
	const loses = () => reloadLosesWork({ projection, managedSession: null });
	const line = posted(f, "said earlier", 7);
	f.actions.setDraft("half written");
	store.startChange(projection, line, "said earlier");
	assertEquals(loses(), false);
	f.actions.setDraft("said better");
	assertEquals(loses(), true);
	f.actions.resumeDraft();
	assertEquals(loses(), false);
});

Deno.test("a command pressed over an edit nobody typed in keeps a draft written in another tab", () => {
	using f = fixture();
	const line = posted(f, "said earlier", 7);
	store.startChange(f.page.projection, line, "said earlier");
	f.shared.set(f.first.persistId, "written in another tab");
	f.actions.startCommand("/subject hello");
	assertEquals(f.shared.get(f.first.persistId), "written in another tab");
	f.actions.resumeDraft();
	assertEquals(held(f), ["written in another tab", 0, undefined]);
});

Deno.test("a message written over a draft another tab has rewritten is sent", async () => {
	using f = fixture({ say: () => {} });
	f.actions.setDraft("half written");
	f.session.drafts.flush = () => Promise.reject(new WorkspaceConflict());
	f.actions.startCommand("/subject hello");
	f.submit("an ordinary line");
	f.completion.resolve();
	await tick();
	assertEquals(f.commands.map(([verb, args]) => [verb, args[1]]), [["say", "an ordinary line"]]);
	assertEquals(held(f), ["half written", 0, undefined]);
});

for (
	const [ending, sent] of [["typed into", ["editLine"]], ["put away", []], ["put away and begun again", [
		"editLine",
	]]] as const
) {
	Deno.test(`a change waiting behind a send, then ${ending}, is sent ${sent.length} times`, async () => {
		using f = fixture();
		const line = posted(f, "said earlier", 7);
		f.submit("a message");
		await settled();
		store.startChange(f.page.projection, line, "said earlier");
		f.submit("said better");
		await settled();
		if (ending === "typed into") f.actions.setDraft("said better!");
		else f.actions.resumeDraft();
		if (ending === "put away and begun again") {
			assertEquals(f.page.projection.get().waitingSends.size, 0, "nothing waits any more");
			store.startChange(f.page.projection, line, "said earlier");
			f.submit("said best");
			await settled();
		}
		f.completion.resolve();
		await settled();
		const changes = f.commands.filter(([verb]) => verb === "editLine");
		assertEquals(changes.map(([verb]) => verb), [...sent]);
		if (ending === "typed into") {
			assert(JSON.stringify(changes[0]).includes('"said better"'), "it goes as it was submitted");
			assertEquals(held(f), ["said better!", 0, line], "and the newer words stay");
		}
		if (ending === "put away and begun again") {
			assert(JSON.stringify(changes[0]).includes('"said best"'), "the one begun again goes");
		}
		assertEquals(f.page.projection.get().toasts.length, 0);
	});
}

Deno.test("a change put away and refused, then sent and refused again, stays only in the composer", async () => {
	using f = fixture();
	const line = posted(f, "said earlier", 7);
	store.startChange(f.page.projection, line, "said earlier");
	f.submit("said better");
	await settled();
	f.actions.resumeDraft();
	f.completion.reject(limited(1));
	await settled();
	assertEquals(held(f), ["said better", 0, line], "it comes back");
	await new Promise((resolve) => setTimeout(resolve, 20));
	f.actions.send();
	await settled();
	assertEquals(f.commands.filter(([verb]) => verb === "editLine").length, 2, "it was sent again");
	assertEquals(held(f), ["said better", 0, line]);
	assertEquals(lines(f)[0].editFailure, undefined, "and the line does not say it too");
});
