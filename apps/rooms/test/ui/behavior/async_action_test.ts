// A control's asynchronous work runs once per press, reports its refusal, and
// says nothing after the reader stops it or the control goes away. While it
// runs, the control keeps the keyboard and refuses the press.
import "../../support/match_media.ts";
import { assert, assertEquals } from "../../support/assert.ts";
import { deferred } from "../../support/viewer.ts";
import { ActionRun, withCleanup } from "../../../web/ui/behavior/async_action.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { Button } from "../../../web/ui/controls/Button.tsx";
import { Switch } from "../../../web/ui/controls/Switch.tsx";
import { IconButton } from "../../../web/ui/controls/IconButton.tsx";
import { StandingMenu } from "../../../web/ui/rooms/Standing.tsx";
import { RoomsStoreProvider } from "../../../web/ui/state/use_state.ts";
import { RoomsStore } from "../../../web/ui/state/store.ts";
import { RoomAccessControl } from "../../../web/ui/cards/RoomAccess.tsx";
import { openRoomPolicy } from "../../../web/ui/state/rooms/room_policy.ts";
import { Input } from "../../../web/ui/controls/Input.tsx";
import { Textarea } from "../../../web/ui/controls/Textarea.tsx";
import { Checkbox } from "../../../web/ui/controls/Checkbox.tsx";
import { Choice } from "../../../web/ui/controls/Choices.tsx";
import { EntryAct } from "../../../web/ui/controls/EntryAct.tsx";
import { attributes, pressState } from "../../support/markup.ts";

function action(work: (signal: AbortSignal) => Promise<string | void>) {
	let changes = 0;
	const run = new ActionRun(() => work, () => changes++);
	return { run, changes: () => changes };
}

Deno.test("a second press while the work runs is the same press", async () => {
	const done = deferred<void>();
	let started = 0;
	const { run } = action(() => {
		started++;
		return done.promise;
	});
	const first = run.run();
	const second = run.run();
	assertEquals(first === second, true);
	assertEquals([started, run.busy], [1, true]);
	done.resolve();
	await first;
	assertEquals([run.busy, run.why], [false, ""]);
});

Deno.test("a refusal is kept until the next press or an edit clears it", async () => {
	const { run } = action(() => Promise.reject(new Error("the directory refused")));
	await run.run();
	assertEquals(run.why.includes("the directory refused"), true);
	run.clear();
	assertEquals(run.why, "");
});

Deno.test("a refusal the work returns is the run's refusal, and the next press clears it at once", async () => {
	const done = deferred<void>();
	const answers: Promise<string | void>[] = [Promise.resolve("the directory refused"), done.promise];
	const { run } = action(() => answers.shift() ?? Promise.resolve());
	await run.run();
	assertEquals(run.why, "the directory refused");
	const second = run.run();
	assertEquals([run.busy, run.why], [true, ""]);
	done.resolve();
	await second;
	assertEquals(run.why, "");
});

Deno.test("a stopped run drops the refusal its work returns", async () => {
	const { run } = action((signal) =>
		new Promise((resolve) => signal.addEventListener("abort", () => resolve("too late to say")))
	);
	const pending = run.run();
	run.cancel();
	await pending;
	assertEquals([run.busy, run.why], [false, ""]);
});

Deno.test("a stopped run reports nothing", async () => {
	const { run } = action((signal) =>
		new Promise((_, reject) => signal.addEventListener("abort", () => reject(new Error("aborted"))))
	);
	const pending = run.run();
	run.cancel();
	await pending;
	assertEquals([run.busy, run.why], [false, ""]);
});

Deno.test("a closed control aborts its run and repaints nothing after it", async () => {
	let seen: AbortSignal | null = null;
	const done = deferred<void>();
	const { run, changes } = action((signal) => {
		seen = signal;
		return done.promise;
	});
	const pending = run.run();
	const before = changes();
	run.close();
	assertEquals(seen!.aborted, true);
	done.resolve();
	await pending;
	assertEquals(changes(), before);
	await run.run();
	assertEquals(changes(), before);
});

Deno.test("a closed control drops the refusal its work returns and repaints nothing after it", async () => {
	const done = deferred<string>();
	const { run, changes } = action(() => done.promise);
	const pending = run.run();
	const before = changes();
	run.close();
	done.resolve("too late to say");
	await pending;
	assertEquals([run.why, changes()], ["", before]);
});

Deno.test("a closed control with somewhere to say it lets its act finish and says its refusal there", async () => {
	const answers = [deferred<string>(), deferred<string>()];
	const late: string[] = [];
	const signals: AbortSignal[] = [];
	let press = 0;
	let changes = 0;
	const run = new ActionRun(
		() => (signal: AbortSignal) => {
			signals.push(signal);
			return answers[press++].promise;
		},
		() => changes++,
		() => (why) => late.push(why),
	);
	const shown = run.run();
	answers[0].resolve("said in place");
	await shown;
	assertEquals([run.why, late], ["said in place", []]);
	const left = run.run();
	const before = changes;
	run.close();
	assertEquals(signals[1].aborted, false, "leaving the card is not taking the act back");
	answers[1].resolve("the directory refused");
	await left;
	assertEquals([late, changes], [["the directory refused"], before]);
});

Deno.test("a late refusal is worded as the control stood at the press, whatever it holds by the answer", async () => {
	const answer = deferred<string>();
	const said: string[] = [];
	let field = "bo";
	const run = new ActionRun(
		() => () => answer.promise,
		() => {},
		() => {
			const name = field;
			return (why) => said.push(`${name}: ${why}`);
		},
	);
	const pressed = run.run();
	field = "";
	run.close();
	answer.resolve("the route broke");
	await pressed;
	assertEquals(said, ["bo: the route broke"]);
});

Deno.test("stop and remount retain the worker until it drains", async () => {
	const done = deferred<void>();
	let started = 0;
	const { run } = action(() => {
		started++;
		return done.promise;
	});
	const first = run.run();
	run.cancel();
	assertEquals(run.run() === first, true);
	run.close();
	run.reopen();
	assertEquals(run.run() === first, true);
	assertEquals([started, run.busy], [1, true]);
	done.resolve();
	await first;
	await run.run();
	assertEquals([started, run.busy], [2, false]);
});

Deno.test("a synchronous throw is a refusal, not an escaped exception", async () => {
	const { run } = action(() => {
		throw new Error("no held control");
	});
	await run.run();
	assertEquals(run.why.includes("no held control"), true);
});

import {
	busyChange,
	busyField,
	busyPress,
	PRESENTATION,
	PresentationRun,
	watchVisibility,
} from "../../../web/ui/behavior/presentation.ts";

for (const delay of [PRESENTATION.busy, PRESENTATION.sending, PRESENTATION.connection]) {
	Deno.test(`progress appears at ${delay}ms and retired timers cannot paint a later run`, () => {
		let now = 0;
		let changes = 0;
		const callbacks: (() => void)[] = [];
		const timers = new Set<symbol>();
		const run = new PresentationRun(() => changes++, {
			now: () => now,
			after: (_ms, callback) => {
				const token = Symbol();
				timers.add(token);
				callbacks.push(() => {
					timers.delete(token);
					callback();
				});
				return () => {
					timers.delete(token);
				};
			},
		});
		run.start("first", delay);
		now = delay - 1;
		assertEquals(run.visible("first", delay), false);
		now++;
		assertEquals(run.visible("first", delay), true);
		callbacks.shift()!();
		run.start("second", delay);
		assertEquals(run.visible("first", delay), false);
		assertEquals(run.visible("second", delay), false);
		const old = callbacks.shift()!;
		run.close();
		run.start("third", delay);
		const before = changes;
		now += delay * 10;
		old();
		assertEquals(changes, before);
		assertEquals(run.visible("third", delay), true);
		run.close();
		assertEquals(timers.size, 0);
	});
}

Deno.test("a wait that a sleeping tab outlasted shows on its return and clears on close", () => {
	let now = 0;
	const run = new PresentationRun(() => {}, { now: () => now, after: () => () => {} });
	run.start("sleeping", PRESENTATION.busy);
	now = 10_000;
	assertEquals(run.visible("sleeping", PRESENTATION.busy), true);
	run.close();
	assertEquals(run.visible("sleeping", PRESENTATION.busy), false);
});

Deno.test("only a pending wait listens for the tab becoming visible", () => {
	const target = new EventTarget();
	let added = 0;
	let removed = 0;
	const add = target.addEventListener.bind(target);
	const remove = target.removeEventListener.bind(target);
	target.addEventListener = (...args: Parameters<EventTarget["addEventListener"]>) => (added++, add(...args));
	target.removeEventListener = (
		...args: Parameters<EventTarget["removeEventListener"]>
	) => (removed++, remove(...args));
	let woken = 0;
	watchVisibility(false, () => woken++, target)();
	assertEquals([added, removed], [0, 0]);
	const stop = watchVisibility(true, () => woken++, target);
	const other = watchVisibility(true, () => woken++, target);
	assertEquals(added, 1);
	target.dispatchEvent(new Event("visibilitychange"));
	assertEquals(woken, 2);
	stop();
	assertEquals(removed, 0);
	target.dispatchEvent(new Event("visibilitychange"));
	assertEquals(woken, 3);
	other();
	assertEquals(removed, 1);
	target.dispatchEvent(new Event("visibilitychange"));
	assertEquals(woken, 3);
});

Deno.test("a busy control refuses its press and keeps it from submitting, and an idle one hands over the caller's own", () => {
	let pressed = 0;
	let prevented = 0;
	const event = { preventDefault: () => prevented++ };
	const onClick = () => pressed++;
	const busy = busyPress(true, false, onClick);
	assert(busy === busyPress(true, true, undefined), "every busy press is one shared answer");
	assertEquals([busy.disabled, busy["aria-disabled"]], [false, true]);
	busy.onClick?.(event);
	assertEquals([pressed, prevented], [0, 1], "a busy press does nothing, not even its default");
	const idle = busyPress(false, false, onClick);
	assert(idle.onClick === onClick, "an idle control's press is the caller's own handler");
	assertEquals(idle["aria-disabled"], undefined);
	assertEquals(busyPress(false, false, undefined).onClick, undefined, "an absent handler stays absent");
	assertEquals(busyPress(false, true, onClick).disabled, true, "an idle control keeps its caller's bar");
});

Deno.test("a busy control keeps the keyboard even when disabled, and an idle disabled one does not", () => {
	const drawn = (control: "button" | "icon" | "switch" | "standing", busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(
			control === "button"
				? createElement(Button, { id: "pressed", busy, disabled }, "Save")
				: control === "icon"
				? createElement(IconButton, { id: "pressed", icon: "download", label: "Save", busy, disabled })
				: control === "switch"
				? createElement(Switch, { id: "pressed", checked: false, label: "Save", busy, disabled })
				: createElement(
					RoomsStoreProvider,
					{ value: new RoomsStore() },
					createElement(StandingMenu, {
						id: "pressed",
						own: null,
						effective: "",
						about: "you",
						onSay: () => {},
						pending: busy,
						disabled,
					}),
				),
		);
	for (const control of ["button", "icon", "switch", "standing"] as const) {
		assertEquals(
			pressState(drawn(control, true, false), "pressed"),
			"busy",
			`a busy ${control} is refused, not disabled`,
		);
		assertEquals(
			pressState(drawn(control, true, true), "pressed"),
			"busy",
			`a busy ${control} given its group's flag is still in flight`,
		);
		assertEquals(
			pressState(drawn(control, false, true), "pressed"),
			"disabled",
			`an idle disabled ${control} stays disabled`,
		);
		assertEquals(pressState(drawn(control, false, false), "pressed"), "offered", `a ${control} at rest is offered`);
	}
});

Deno.test("a room's access change keeps the keyboard while it runs, though its card's work holds the rest", () => {
	// The shape the room capabilities card hands it: `disabled` is the card's
	// in-flight flag, which counts this change's own work too.
	const drawn = (busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(
			createElement(RoomAccessControl, { policy: openRoomPolicy(), busy, disabled, onChange: () => {} }),
		);
	assertEquals(pressState(drawn(true, true), "convcardRoomPolicy"), "busy", "the pressed change stays in reach");
	assertEquals(pressState(drawn(false, true), "convcardRoomPolicy"), "disabled", "another act's work bars it");
	assertEquals(pressState(drawn(false, false), "convcardRoomPolicy"), "offered");
});

Deno.test("a field whose form is in flight holds its text and keeps the keyboard, and an idle one takes its caller's bar", () => {
	const busy = busyField(true, false);
	assert(busy === busyField(true, true), "every busy field is one shared answer");
	assertEquals([busy.readOnly, busy.disabled], [true, false]);
	assertEquals(busyField(false, true), { disabled: true }, "an idle field keeps its caller's bar");
	assertEquals(busyField(false, undefined), { disabled: false });
	assert(!("readOnly" in busyField(false, false)), "an idle field leaves its caller's read-only alone");
});

Deno.test("a busy text field is read-only, never disabled, and says nothing new", () => {
	const drawn = (element: ReturnType<typeof createElement>) => attributes(renderToStaticMarkup(element), "field");
	for (
		const [what, field] of [
			["Input busy", drawn(createElement(Input, { id: "field", busy: true }))],
			["Input busy disabled", drawn(createElement(Input, { id: "field", busy: true, disabled: true }))],
			["Textarea busy", drawn(createElement(Textarea, { id: "field", busy: true }))],
		] as const
	) {
		assert(field.has("readonly") && !field.has("disabled"), `${what} holds its text and keeps the keyboard`);
		assert(!field.has("aria-busy") && !field.has("aria-disabled"), `${what} announces nothing it did not before`);
	}
	const barred = drawn(createElement(Input, { id: "field", disabled: true }));
	assert(barred.has("disabled") && !barred.has("readonly"), "an idle disabled field stays disabled");
	assert(drawn(createElement(Input, { id: "field", readOnly: true })).has("readonly"), "a caller's read-only stands");
});

Deno.test("a busy checkbox refuses its change and keeps the keyboard, and an idle one hands over the caller's own", () => {
	let changed = 0;
	let prevented = 0;
	const onChange = () => changed++;
	const busy = busyChange(true, false, onChange);
	assert(busy === busyChange(true, true, undefined), "every busy change is one shared answer");
	busy.onChange?.({ preventDefault: () => prevented++ });
	assertEquals([changed, prevented], [0, 1], "a busy change does nothing, and the mark goes back");
	assert(busyChange(false, false, onChange).onChange === onChange, "an idle change is the caller's own handler");
	const drawn = (busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(createElement(Checkbox, { id: "mark", busy, disabled, onChange }));
	assertEquals(pressState(drawn(true, true), "mark"), "busy", "a busy checkbox given its form's flag is in flight");
	assertEquals(pressState(drawn(false, true), "mark"), "disabled");
	assertEquals(pressState(drawn(false, false), "mark"), "offered");
});

Deno.test("a busy answer in a form keeps the keyboard as a busy checkbox does", () => {
	const drawn = (busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(
			createElement(Choice, {
				id: "answer",
				name: "question",
				busy,
				disabled,
				onChange: () => {},
				children: "Answer",
			}),
		);
	assertEquals(pressState(drawn(true, true), "answer"), "busy", "a busy answer given its form's flag is in flight");
	assertEquals(pressState(drawn(false, true), "answer"), "disabled");
	assertEquals(pressState(drawn(false, false), "answer"), "offered");
});

Deno.test("a pressed act in a well keeps the keyboard while its work runs, and another act's work bars it", () => {
	const drawn = (busy: boolean, disabled: boolean) =>
		renderToStaticMarkup(
			createElement(EntryAct, { name: "Server", id: "act", act: "Use", busy, disabled, onClick: () => {} }),
		);
	assertEquals(pressState(drawn(true, false), "act"), "busy");
	assertEquals(pressState(drawn(true, true), "act"), "busy", "a busy act given another's flag is still in flight");
	assertEquals(pressState(drawn(false, true), "act"), "disabled");
	assertEquals(pressState(drawn(false, false), "act"), "offered");
});

Deno.test("a press from another control in the same turn is the press already running", async () => {
	// The home choice's shape: two controls ask one action, each naming itself.
	const done = deferred<void>();
	const asked: string[] = [];
	const run = new ActionRun<[string]>(() => (_signal, from) => {
		asked.push(from);
		return done.promise;
	}, () => {});
	const first = run.run("select");
	assertEquals(run.run("served") === first, true, "the second control's press joins the first");
	assertEquals(asked, ["select"]);
	done.resolve();
	await first;
	await run.run("served");
	assertEquals(asked, ["select", "served"], "a press after the first lands runs on its own");
});

Deno.test("a field in flight keeps its resting look and only a disabled one looks refused", async () => {
	const css = await Deno.readTextFile(new URL("../../../web/ui/styles/forms.css", import.meta.url));
	const rule = (selector: string) => {
		const at = css.indexOf(`\n${selector} {\n`);
		assert(at >= 0 && css.indexOf(`\n${selector} {\n`, at + 1) < 0, `one rule for ${selector}`);
		return css.slice(at, css.indexOf("\n}", at));
	};
	const refused = rule(".card-plane .field:disabled");
	assert(refused.includes("opacity") && refused.includes("cursor: not-allowed"), "a disabled field looks refused");
	assertEquals(rule('.card-plane .field[aria-disabled="true"]').trim().split("\n").slice(1), ["\tcursor: progress;"]);
	assert(
		!css.includes('.field:is(:disabled, [aria-disabled="true"])'),
		"the refused look leaves a field in flight alone",
	);
});

Deno.test("closing uses the late refusal handler that belonged to the press", async () => {
	const answer = deferred<string>();
	const said: string[] = [];
	let report: ((why: string) => void) | undefined = (why) => said.push(why);
	const run = new ActionRun(() => () => answer.promise, () => {}, () => report);
	const pending = run.run();
	report = undefined;
	run.close();
	answer.resolve("failed after navigation");
	await pending;
	assertEquals(said, ["failed after navigation"]);
});

Deno.test("action views keep render status separate from the outcome a continuation reads", async () => {
	const answer = deferred<string>();
	const owner = new ActionRun<[]>(() => () => answer.promise, () => {});
	const idle = owner.view();
	const pending = idle.run();
	const busy = owner.view();
	assert(!idle.busy && busy.busy, "the old render stays idle");
	assert(idle.run === busy.run && idle.cancel === busy.cancel && idle.clear === busy.clear, "stable handlers");
	assert(busy.run() === pending, "one work owner across renders");
	answer.resolve("refused");
	await pending;
	const ended = owner.view();
	assertEquals([idle.why, busy.why, ended.why, busy.owner.why], ["", "", "refused", "refused"]);
	ended.clear();
	assertEquals([ended.why, owner.view().why], ["refused", ""]);
});

Deno.test("cleanup releases once on synchronous throws, rejection and a refusal handler that throws", async () => {
	const fault = new Error("failed");
	for (
		const work of [() => {
			throw fault;
		}, () => Promise.reject(fault)]
	) {
		let releases = 0;
		const release = () => {
			releases++;
		};
		assertEquals(await withCleanup<string>(work, release, () => "refused"), "refused");
		assertEquals(releases, 1);
		const result = await withCleanup(work, release, () => {
			throw fault;
		}).catch((error) => error);
		assert(result === fault, "the refusal is preserved");
		assertEquals(releases, 2);
	}
});
