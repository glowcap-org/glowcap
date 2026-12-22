// Changing a line, or a command the page writes for the reader, takes the
// composer from what they had there and gives it back.
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
import { reloadLosesWork } from "../../../web/ui/build_reload.ts";
import { WorkspaceConflict } from "../../../web/ui/session/managed/operation.ts";

type Fixture = ReturnType<typeof fixture>;
const picked = () => new File(["x"], "plan.txt");
const held = (f: Fixture) => {
	const { text, files, changing } = store.activeDraft(f.page.projection);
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
			const f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
			try {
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
			} finally {
				f.close();
			}
		});
	}
}

Deno.test("a command started while changing a line is sent as a command, and the change comes back", async () => {
	const ran: string[] = [];
	const f = fixture({
		unignore: (name) => {
			ran.push(name);
			return Promise.resolve(true);
		},
		say: () => {},
	});
	try {
		const line = posted(f, "said earlier", 7);
		store.startChange(f.page.projection, line, "said earlier");
		f.actions.setDraft("said better");
		f.actions.startCommand("/unignore ada");
		f.actions.send();
		await tick();
		assertEquals([ran, f.commands.length], [["ada"], 0], "the line is not changed to the command");
		assertEquals(held(f), ["said better", 0, line]);
	} finally {
		f.close();
	}
});

Deno.test("a refused command comes back over the draft it interrupted", async () => {
	const f = fixture({ unignore: () => Promise.reject(new Error("refused")), say: () => {} });
	try {
		f.actions.setDraft("half written");
		f.actions.startCommand("/unignore ada");
		f.actions.send();
		await tick();
		assertEquals(held(f)[0], "/unignore ada");
		f.actions.resumeDraft();
		assertEquals(held(f)[0], "half written");
	} finally {
		f.close();
	}
});

Deno.test("only words of the reader's are set aside, and pressing Edit again keeps the change", () => {
	const f = fixture();
	try {
		const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
		f.actions.setDraft("half written");
		store.startChange(f.page.projection, one, "one");
		store.startChange(f.page.projection, two, "two");
		f.actions.setDraft("two, changed");
		store.startChange(f.page.projection, two, "two");
		assertEquals(held(f)[0], "two, changed");
		f.actions.resumeDraft();
		assertEquals(held(f), ["half written", 0, undefined], "the untouched change to the first line is not kept");
	} finally {
		f.close();
	}
});

Deno.test("a change that lands under a later one never comes back", async () => {
	const f = fixture();
	try {
		const [one, two] = [posted(f, "one", 7), posted(f, "two", 8)];
		f.actions.setDraft("half written");
		store.startChange(f.page.projection, one, "one");
		f.actions.setDraft("one, changed");
		f.actions.send();
		await tick();
		store.startChange(f.page.projection, two, "two");
		f.completion.resolve();
		await tick();
		f.actions.resumeDraft();
		assertEquals(held(f), ["half written", 0, undefined]);
	} finally {
		f.close();
	}
});

Deno.test("a reload asks for a withdrawn line's words until the session keeps them", () => {
	const f = fixture();
	try {
		const { projection } = f.page;
		const loses = () => reloadLosesWork({ projection, managedSession: null });
		const line = posted(f, "said earlier", 7);
		store.startChange(projection, line, "said earlier");
		f.actions.setDraft("said better");
		store.applyLineChange(projection, f.first.key, 7, { withdrawn: true });
		assertEquals([held(f)[0], f.drafts, loses()], ["said better", [], true]);
		f.actions.setDraft("said better still");
		assertEquals([f.drafts.at(-1)?.[1], loses()], ["said better still", false]);
	} finally {
		f.close();
	}
});

Deno.test("a reload asks for a command typed where no session keeps drafts", () => {
	const f = fixture();
	try {
		const { projection } = f.page;
		const loses = () => reloadLosesWork({ projection, managedSession: null });
		f.actions.setDraft("kept by the session");
		assertEquals(loses(), false);
		store.switchTo(projection, store.ensureDirectory(projection, f.directory).key);
		f.actions.setDraft("/msg bob a long note");
		assertEquals(loses(), true);
		f.actions.setDraft("");
		assertEquals(loses(), false);
	} finally {
		f.close();
	}
});

Deno.test("a command runs over a draft another tab has rewritten", async () => {
	const ran: string[] = [];
	const f = fixture({
		unignore: (name) => {
			ran.push(name);
			return Promise.resolve(true);
		},
		say: () => {},
	});
	try {
		f.actions.setDraft("half written");
		f.session.drafts.flush = () => Promise.reject(new WorkspaceConflict());
		f.actions.startCommand("/unignore ada");
		f.actions.send();
		await tick();
		assertEquals([ran, held(f)], [["ada"], ["half written", 0, undefined]]);
	} finally {
		f.close();
	}
});

for (const ending of ["backed out", "sent"] as const) {
	Deno.test(`words left by a withdrawn line come back once a command over them is ${ending}`, async () => {
		const f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
		try {
			const { projection } = f.page;
			const line = posted(f, "said earlier", 7);
			store.startChange(projection, line, "said earlier");
			f.actions.setDraft("said better");
			f.actions.startCommand("/unignore ada");
			store.applyLineChange(projection, f.first.key, 7, { withdrawn: true });
			if (ending === "backed out") f.actions.resumeDraft();
			else f.actions.send();
			await tick();
			assertEquals(held(f), ["said better", 0, undefined]);
			assertEquals(f.drafts.at(-1), [f.first.persistId, "said better"], "and the session keeps them");
			assertEquals(reloadLosesWork({ projection, managedSession: null }), false);
		} finally {
			f.close();
		}
	});
}

Deno.test("a change whose line is withdrawn keeps its words and the draft under them", () => {
	const f = fixture();
	try {
		const { projection } = f.page;
		const line = posted(f, "said earlier", 7);
		f.actions.setDraft("half written");
		store.startChange(projection, line, "said earlier");
		f.actions.setDraft("said better");
		store.applyLineChange(projection, f.first.key, 7, { withdrawn: true });
		assertEquals(held(f), ["said better", 0, undefined]);
		f.actions.resumeDraft();
		assertEquals(held(f), ["half written", 0, undefined]);
	} finally {
		f.close();
	}
});

for (const kind of ["edit", "command"] as const) {
	for (const ending of ["backed out", "sent"] as const) {
		for (const elsewhere of ["", "half written, and more"]) {
			const change = elsewhere === "" ? "sent" : "rewritten";
			Deno.test(`a draft ${change} in another tab is not undone when a ${kind} here is ${ending}`, async () => {
				const f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
				try {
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
				} finally {
					f.close();
				}
			});
		}
	}
}

Deno.test("a reload asks for words written over a draft, and not for a line only opened to change", () => {
	const f = fixture();
	try {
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
	} finally {
		f.close();
	}
});

Deno.test("a command pressed over an edit nobody typed in keeps a draft written in another tab", () => {
	const f = fixture();
	try {
		const line = posted(f, "said earlier", 7);
		store.startChange(f.page.projection, line, "said earlier");
		f.shared.set(f.first.persistId, "written in another tab");
		f.actions.startCommand("/subject hello");
		assertEquals(f.shared.get(f.first.persistId), "written in another tab");
		f.actions.resumeDraft();
		assertEquals(held(f), ["written in another tab", 0, undefined]);
	} finally {
		f.close();
	}
});

Deno.test("a message written over a draft another tab has rewritten is sent", async () => {
	const f = fixture({ say: () => {} });
	try {
		f.actions.setDraft("half written");
		f.session.drafts.flush = () => Promise.reject(new WorkspaceConflict());
		f.actions.startCommand("/subject hello");
		f.actions.setDraft("an ordinary line");
		f.actions.send();
		f.completion.resolve();
		await tick();
		assertEquals(f.commands.map(([verb, args]) => [verb, args[1]]), [["say", "an ordinary line"]]);
		assertEquals(held(f), ["half written", 0, undefined]);
	} finally {
		f.close();
	}
});
