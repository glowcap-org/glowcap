// A change whose receipt the session no longer holds ends what shows it, and the
// composer's own settlement agrees: a send or change the page saw commit was
// delivered and its words cleared, and a draft lets go of an id the session no
// longer holds.
import { assert, assertEquals } from "../../assert.ts";
import { type ReceiptVerdict, verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { ResultAcquisitionError } from "../../../web/ui/session/managed/operation.ts";
import { intentWords } from "../../../web/ui/session/managed/sent_words.ts";
import { composerWordsPlaced } from "../../../lib/text/controls.ts";
import { fixture, store, tick } from "./fixture.ts";

/** End `id` on the page as the projection does when the session hears the
 * verdict, before the gesture hears it. */
function hear(f: ReturnType<typeof fixture>, id: string, verdict: ReceiptVerdict): Error {
	Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
	store.endChange(
		f.page.projection,
		id,
		verdict === "result-expired"
			? { committed: true }
			: { committed: false, refusal: refusalText(verdictRefusal(verdict)) },
	);
	return verdictRefusal(verdict);
}

for (const verdict of ["result-expired", "receipt-lost"] as const) {
	Deno.test(`a send whose receipt left the session after a relink ends as ${verdict}`, async () => {
		const f = fixture();
		try {
			f.executing((id) => Promise.reject(hear(f, id, verdict)));
			f.actions.setDraft("sent as the link was replaced");
			f.actions.send();
			await tick();
			const line = store.historyOf(f.page.projection, f.first.key).find((item) => item.kind === "chat");
			assert(line?.kind === "chat", "the line is still shown");
			assertEquals(
				[line.state, line.retryable, line.operation, store.activeDraft(f.page.projection).text],
				verdict === "result-expired"
					? [undefined, undefined, undefined, ""]
					: ["unconfirmed", false, undefined, "sent as the link was replaced"],
				"a delivered send is confirmed and its words are not offered again",
			);
		} finally {
			f.close();
		}
	});

	Deno.test(`a send the room echoed before its receipt ended as ${verdict} arrived, and its words stay cleared`, async () => {
		const f = fixture();
		try {
			f.executing((id) => {
				const line = store.historyOf(f.page.projection, f.first.key).find((item) =>
					item.kind === "chat" && item.operation === id
				);
				assert(line != null, "the send is shown");
				// The room's copy of the line folds into the bubble first.
				store.updateItem(f.page.projection, f.first.key, line.id, { lineId: 5, held: true });
				return Promise.reject(hear(f, id, verdict));
			});
			f.actions.setDraft("echoed before the verdict");
			f.actions.send();
			await tick();
			const line = store.historyOf(f.page.projection, f.first.key).find((item) => item.kind === "chat");
			assert(line?.kind === "chat", "the line is still shown");
			assertEquals(
				[line.state, line.operation, line.lineId, store.activeDraft(f.page.projection).text],
				[undefined, undefined, 5, ""],
			);
			assertEquals(f.page.projection.get().toasts, [], "nothing says it may not have gone through");
		} finally {
			f.close();
		}
	});

	for (const kind of ["edit", "refile"] as const) {
		for (const entry of ["first press", "retry"] as const) {
			Deno.test(`a draft that ${kind}s a line and ends as ${verdict} at its ${entry} settles its words`, async () => {
				const f = fixture();
				const asked: string[] = [];
				const ran: string[] = [];
				try {
					const original = store.chatItem(f.page.projection, "ada", "caption", true);
					store.deliver(f.page.projection, f.first.key, { ...original, lineId: 7, held: true });
					if (kind === "edit") store.startChange(f.page.projection, original.id, "new caption");
					else store.startRefile(f.page.projection, original.id, "new caption", []);
					f.executing((id) => {
						ran.push(id);
						if (entry === "first press" || ran.length > 1) return Promise.reject(hear(f, id, verdict));
						Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
						return Promise.reject(new Error("admission acknowledgement lost"));
					});
					f.session.completeOperation = (id: string) => {
						asked.push(id);
						const refusal = hear(f, id, verdict);
						return verdict === "result-expired" ? Promise.resolve(true) : Promise.reject(refusal);
					};
					for (let press = 0; press < 3; press++) {
						f.actions.send();
						await tick();
					}
					const draft = store.activeDraft(f.page.projection);
					const presses = entry === "retry" && verdict === "receipt-lost"
						? 2
						: verdict === "receipt-lost"
						? 3
						: 1;
					assertEquals(
						[asked, ran.length, draft.text, draft.changing],
						[
							entry === "retry" ? [ran[0]] : [],
							presses,
							...(verdict === "result-expired" ? ["", undefined] : ["new caption", original.id]),
						],
						"a change that went through clears its words, and one that may not have keeps them for a change of its own",
					);
					const line = store.historyOf(f.page.projection, f.first.key).find((item) =>
						item.id === original.id
					);
					assert(line?.kind === "chat", "the line is still shown");
					assertEquals(
						line.text,
						kind === "edit" && verdict === "result-expired" ? "new caption" : "caption",
						"an edit that went through shows its words",
					);
				} finally {
					f.close();
				}
			});
		}
	}
}

Deno.test("a refile that may not have gone through is not sent again over a line that changed since", async () => {
	const f = fixture();
	const ran: string[] = [];
	try {
		const projection = f.page.projection;
		const file = store.attachmentView(projection, { name: "a.png", mime: "image/png", size: 1 });
		const original = store.chatItem(projection, "ada", "caption", true, undefined, [file]);
		store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
		store.startRefile(projection, original.id, "new caption", [file]);
		f.executing((id) => {
			ran.push(id);
			return Promise.reject(hear(f, id, "receipt-lost"));
		});
		f.actions.send();
		await tick();
		// The refile landed after all: the room's copy holds its files under new names.
		const landed = store.attachmentView(projection, { name: "a.png", mime: "image/png", size: 1 });
		store.updateItem(projection, f.first.key, original.id, { attachments: [landed] });
		f.actions.send();
		await tick();
		assertEquals(ran.length, 1, "the second press sends nothing");
		const draft = store.activeDraft(projection);
		assertEquals(
			[draft.text, draft.keeping?.map((kept) => kept.id)],
			["new caption", [landed.id]],
			"the words stay for the person to review, keeping the file as the line holds it now",
		);
		assertEquals(
			projection.get().toasts.map((toast) => toast.text).includes(
				refusalText(new LocalRefusal("message-selection-changed")),
			),
			true,
		);
		f.actions.send();
		await tick();
		assertEquals(ran.length, 2, "the reviewed change can be sent");
	} finally {
		f.close();
	}
});

for (const after of ["shows the change", "lost a kept file"] as const) {
	Deno.test(`a refile pressed again over a line that ${after} sends nothing`, async () => {
		const f = fixture();
		const ran: string[] = [];
		try {
			const projection = f.page.projection;
			const file = store.attachmentView(projection, { name: "a.png", mime: "image/png", size: 1 });
			const original = store.chatItem(projection, "ada", "caption", true, undefined, [file]);
			store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
			store.startRefile(projection, original.id, "new caption", [file]);
			f.executing((id) => {
				ran.push(id);
				return Promise.reject(hear(f, id, "receipt-lost"));
			});
			f.actions.send();
			await tick();
			const landed = store.attachmentView(projection, { name: "a.png", mime: "image/png", size: 1 });
			store.updateItem(
				projection,
				f.first.key,
				original.id,
				after === "shows the change"
					? { text: "new caption", attachments: [landed] }
					: { text: "other words", attachments: [] },
			);
			f.actions.send();
			await tick();
			const draft = store.activeDraft(projection);
			const toasts = projection.get().toasts.map((toast) => toast.text);
			assertEquals(ran.length, 1, "the second press sends nothing");
			if (after === "shows the change") {
				assertEquals([draft.text, draft.changing], ["", undefined], "the change went through");
			} else {
				assertEquals([draft.text, draft.keeping], ["new caption", []]);
				assert(toasts.includes(refusalText(new LocalRefusal("message-files-gone"))), "it says what to do");
			}
		} finally {
			f.close();
		}
	});
}

/** The chat line `f` shows first. */
function firstLine(f: ReturnType<typeof fixture>) {
	const line = store.historyOf(f.page.projection, f.first.key).find((item) => item.kind === "chat");
	assert(line?.kind === "chat", "the line is shown");
	return line;
}

for (const typed of [false, true]) {
	Deno.test(
		`words given back for a send that may not have gone through ${
			typed ? "stay once changed" : "clear"
		} when its late copy arrives`,
		async () => {
			const f = fixture();
			try {
				let sent = "";
				f.executing((id) => {
					sent = id;
					return Promise.reject(hear(f, id, "receipt-lost"));
				});
				f.actions.setDraft("late copy");
				f.actions.send();
				await tick();
				assertEquals(store.activeDraft(f.page.projection).text, "late copy");
				const line = firstLine(f);
				assertEquals([line.state, line.correlation], ["unconfirmed", sent], "a late copy can still find it");
				if (typed) f.actions.setDraft("something new");
				// The room's copy folds into the bubble.
				store.updateItem(f.page.projection, f.first.key, line.id, {
					state: undefined,
					correlation: undefined,
					lineId: 5,
				});
				assertEquals(
					[store.activeDraft(f.page.projection).text, f.drafts.at(-1)?.[1]],
					typed ? ["something new", "something new"] : ["", ""],
				);
			} finally {
				f.close();
			}
		},
	);
}

for (const kind of ["edit", "refile"] as const) {
	for (const typed of [false, true]) {
		Deno.test(
			`a draft that ${kind}s a line that may not have changed ${
				typed ? "keeps words changed since" : "clears"
			} when the line shows the change`,
			async () => {
				const f = fixture();
				try {
					const projection = f.page.projection;
					const original = store.chatItem(projection, "ada", "caption", true);
					store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
					if (kind === "edit") store.startChange(projection, original.id, "new caption");
					else store.startRefile(projection, original.id, "new caption", []);
					f.executing((id) => Promise.reject(hear(f, id, "receipt-lost")));
					f.actions.send();
					await tick();
					assertEquals(store.activeDraft(projection).text, "new caption", "the words stay for another press");
					if (typed) f.actions.setDraft("newer caption");
					// The room's copy of the change arrives.
					store.updateItem(projection, f.first.key, original.id, { text: "new caption", edited: true });
					const draft = store.activeDraft(projection);
					assertEquals(
						[draft.text, draft.changing],
						typed ? ["newer caption", original.id] : ["", undefined],
					);
				} finally {
					f.close();
				}
			},
		);
	}
}

for (const kind of ["edit", "refile"] as const) {
	for (const verdict of ["result-expired", "receipt-lost"] as const) {
		Deno.test(
			`${kind === "edit" ? "an edit" : "a refile"} that ${
				verdict === "result-expired" ? "went through" : "the line shows later"
			} brings back the message set aside for it`,
			async () => {
				const f = fixture();
				try {
					const projection = f.page.projection;
					f.actions.setDraft("my message");
					const original = store.chatItem(projection, "ada", "caption", true);
					store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
					if (kind === "edit") store.startChange(projection, original.id, "new caption");
					else store.startRefile(projection, original.id, "new caption", []);
					f.executing((id) => Promise.reject(hear(f, id, verdict)));
					f.actions.send();
					await tick();
					if (verdict === "receipt-lost") {
						store.updateItem(projection, f.first.key, original.id, { text: "new caption", edited: true });
					}
					const draft = store.activeDraft(projection);
					assertEquals(
						[draft.text, draft.changing, f.drafts],
						["my message", undefined, [[f.first.persistId, "my message"]]],
						"the session keeps the message for this tab and every other",
					);
				} finally {
					f.close();
				}
			},
		);
	}
}

Deno.test("a held send let go as never sent shows as failed and gives its words back", async () => {
	const f = fixture();
	try {
		let sent = "";
		f.executing((id) => {
			sent = id;
			Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
			return Promise.reject(new Error("admission acknowledgement lost"));
		});
		f.actions.setDraft("never went out");
		f.actions.send();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "", "the send is held");
		// Letting it go ends its line, then the composer hears the verdict.
		Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
		store.endChange(f.page.projection, sent, {
			committed: false,
			refusal: refusalText(verdictRefusal("not-sent")),
			unsent: true,
		});
		f.session.effects.end(sent, { verdict: "not-sent" });
		const line = firstLine(f);
		assertEquals(
			[line.state, line.operation, line.retryable, store.activeDraft(f.page.projection).text],
			["failed", undefined, false, "never went out"],
		);
	} finally {
		f.close();
	}
});

Deno.test("a held send let go as maybe sent gives its words back until the room's copy arrives", async () => {
	const f = fixture();
	try {
		let sent = "";
		f.executing((id) => {
			sent = id;
			Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
			return Promise.reject(new Error("admission acknowledgement lost"));
		});
		f.actions.setDraft("maybe went out");
		f.actions.send();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "", "the send is held");
		Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
		f.session.effects.end(sent, { verdict: "receipt-lost" });
		assertEquals(
			[firstLine(f).state, firstLine(f).text, store.activeDraft(f.page.projection).text, f.restores],
			["unconfirmed", "maybe went out", "maybe went out", [[f.first.persistId, sent]]],
			"the words go back, marked so a reload still knows the room's copy",
		);
		store.updateItem(f.page.projection, f.first.key, firstLine(f).id, { lineId: 5, held: true });
		assertEquals(store.activeDraft(f.page.projection).text, "", "the room's copy takes them out again");
	} finally {
		f.close();
	}
});

Deno.test("a thread reply no gesture here waited on, let go as never sent, goes back to its thread", () => {
	const f = fixture();
	const word = "d".repeat(32);
	try {
		const words = { conversation: f.first.persistId, text: "a reply", place: { kind: "in", word } } as const;
		store.endChange(f.page.projection, "before the reload", {
			committed: false,
			refusal: refusalText(verdictRefusal("not-sent")),
			unsent: true,
			words,
		});
		f.session.effects.end("before the reload", { verdict: "not-sent", words });
		assertEquals(
			[
				store.draftFor(f.page.projection, store.draftKey(f.first.key, word)).text,
				store.activeDraft(f.page.projection).text,
				f.drafts.at(-1),
				firstLine(f).place,
			],
			["a reply", "", [store.draftKey(f.first.persistId, word), "a reply"], words.place],
			"its words fill the thread's box, and its failed line stays in the thread",
		);
	} finally {
		f.close();
	}
});

for (const typed of ["", "already typed"]) {
	Deno.test(
		`a send no gesture here waited on, let go as never sent, says so and ${
			typed === "" ? "puts its words in the empty message box" : "puts its words after the typed message"
		}`,
		() => {
			const f = fixture();
			try {
				if (typed !== "") f.actions.setDraft(typed);
				f.session.effects.end("before the reload", {
					verdict: "not-sent",
					words: { conversation: f.first.persistId, text: "words kept" },
				});
				const box = typed === "" ? "words kept" : `${typed}\n\nwords kept`;
				assertEquals(
					[store.activeDraft(f.page.projection).text, f.notice()],
					[box, [
						composerWordsPlaced([{ kind: "unsent", words: true, files: false, lost: 0 }], typed !== ""),
					]],
				);
				assertEquals(f.drafts.at(-1), ["first", box], "the session keeps them");
				assertEquals(f.restores, [["first", "before the reload"]], "marked for its copy, after a message too");
			} finally {
				f.close();
			}
		},
	);
}

Deno.test("a send whose own gesture hears it never went out gets back the words it sent", async () => {
	const f = fixture();
	try {
		f.executing((id) => {
			// The session's words are what the send became, not what was typed.
			f.session.effects.end(id, {
				verdict: "not-sent",
				words: { conversation: f.first.persistId, text: "¯\\_(ツ)_/¯" },
			});
			return Promise.reject(new LocalRefusal("not-sent"));
		});
		f.actions.setDraft("/shrug");
		f.actions.send();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "¯\\_(ツ)_/¯");
	} finally {
		f.close();
	}
});

for (
	const [typed, verdict] of [
		["late", "not-sent"],
		["/shrug", "not-sent"],
		["/shrug late", "receipt-lost"],
		["/shrug /join x", "not-sent"],
		["/shrug /join x", "receipt-lost"],
		["//later", "not-sent"],
	] as const
) {
	Deno.test(`words given back after a reload as ${verdict} send again as the first ${typed} sent`, async () => {
		const roster = () => ["bo", "cy"].map((name) => ({ name, online: true, away: "", reachable: true }));
		const room = (f: ReturnType<typeof fixture>) => {
			const row = store.getConv(f.page.projection, f.first.key);
			assert(row?.type === "room", "the room is open");
			store.put(f.page.projection, { ...row, audience: ["bo", "cy"] });
		};
		const said = (f: ReturnType<typeof fixture>) => {
			const say = f.commands.find(([verb]) => verb === "say");
			assert(say != null, "the line is sent");
			return say[1];
		};
		const before = fixture({ roster });
		let first: string[];
		try {
			room(before);
			before.actions.setDraft(typed);
			before.actions.send();
			await tick();
			first = said(before);
		} finally {
			before.close();
		}
		const after = fixture({ roster });
		try {
			room(after);
			const words = intentWords(["before the reload", 1, "say", first]);
			assert(words != null, "the stored request holds the words");
			after.session.effects.end("before the reload", { verdict, words });
			assertEquals(
				store.activeDraft(after.page.projection).text,
				first[1],
				"the box holds exactly what was sent",
			);
			assertEquals(after.restores, [[after.first.persistId, "before the reload"]], "marked for its copy");
			after.actions.send();
			await tick();
			assertEquals([after.commands.map(([verb]) => verb), said(after)[1]], [["say"], first[1]]);
		} finally {
			after.close();
		}
	});
}

for (const leaves of ["without an end", "after its draft moved on"] as const) {
	Deno.test(`a held send stops hearing session changes once it leaves ${leaves}`, async () => {
		const f = fixture();
		try {
			f.executing((id) => {
				Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
				return Promise.reject(new Error("admission acknowledgement lost"));
			});
			f.actions.setDraft("held");
			f.actions.send();
			await tick();
			assertEquals(f.listening(), [1, 1], "the held send waits on its end");
			if (leaves === "without an end") {
				// The change went through, as one finished from the recovery card.
				Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
			} else f.actions.setDraft("something new");
			f.changed();
			await tick();
			// The composer hears every end for the session's life, and session
			// changes only while a send waits.
			assertEquals(f.listening(), [1, 0]);
		} finally {
			f.close();
		}
	});
}

Deno.test("an edit the session refused outright does not wait on the room's copy", async () => {
	const f = fixture();
	const projection = f.page.projection;
	const subscribe = projection.subscribe.bind(projection);
	let open = 0;
	projection.subscribe = (listener) => {
		open++;
		const stop = subscribe(listener);
		return () => {
			open--;
			stop();
		};
	};
	try {
		const original = store.chatItem(projection, "ada", "caption", true);
		store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
		store.startChange(projection, original.id, "new caption");
		f.executing(() => Promise.reject(new Error("the room refused the change")));
		f.actions.send();
		await tick();
		assertEquals(open, 0, "a refused change is not waited on");
	} finally {
		f.close();
	}
});

Deno.test("a send the room echoed whose result still needs recovery keeps its line and says so", async () => {
	const f = fixture();
	const failure = new ResultAcquisitionError(null, new Error("the result read was refused"), null);
	try {
		f.executing((id) => {
			const line = firstLine(f);
			assert(line.operation === id, "the send is shown");
			store.updateItem(f.page.projection, f.first.key, line.id, { lineId: 5, held: true });
			return Promise.reject(failure);
		});
		f.actions.setDraft("echoed, result unread");
		f.actions.send();
		await tick();
		const line = firstLine(f);
		assertEquals([line.state, line.lineId, store.activeDraft(f.page.projection).text], [undefined, 5, ""]);
		assert(
			f.page.projection.get().toasts.some((toast) => toast.text === refusalText(failure)),
			"it says the result still needs recovery",
		);
	} finally {
		f.close();
	}
});
