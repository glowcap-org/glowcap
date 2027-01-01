// The shared one-of-several question, as its callers render it. `Choices` is
// a named radio group and `Choice` one HTML radio input in it, so these read the
// static markup for what a keyboard and a screen reader meet: which answers
// share a group, which one is chosen, and which are closed.

import "../../support/match_media.ts";
import { createElement, type ReactElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { accessText as text, editWords } from "../../../lib/text/access.ts";
import {
	ROOMS_PERMISSIONS,
	type RoomsPermission,
	SESSION_CONTENT,
} from "../../../lib/generated/session_content_data.ts";
import {
	Allowance,
	type AllowanceAnswer,
	allowanceFits,
	allowanceOf,
	answerAllowing,
	NO_ALLOWANCE,
} from "../../../web/ui/controls/Allowance.tsx";
import { Choice, Choices } from "../../../web/ui/controls/Choices.tsx";
import { CeilingQuestion, NO_CEILING } from "../../../web/ui/settings/CeilingQuestion.tsx";
import { PermissionFields, permissionSummary } from "../../../web/ui/settings/PermissionFields.tsx";
import { assertEquals } from "../../support/assert.ts";
import { pressStateOf, tagAttributes } from "../../support/markup.ts";

interface Radio {
	readonly label: string;
	readonly checked: boolean;
	readonly disabled: boolean;
}

/** Each radio group in `markup`, by the id that labels it, with its answers
 * in order. An answer is named by the bold first part of its words. */
function radioGroups(markup: string): Map<string, Radio[]> {
	const groups = new Map<string, Radio[]>();
	const starts = [...markup.matchAll(/role="radiogroup" aria-labelledby="([^"]*)"/g)];
	starts.forEach((start, index) => {
		const end = starts[index + 1]?.index ?? markup.length;
		const body = markup.slice(start.index, end);
		const radios = [...body.matchAll(/<input([^>]*)\/?><span><strong>([^<]*)<\/strong>/g)].map((radio) => ({
			label: radio[2],
			checked: / checked=""/.test(radio[1]),
			disabled: / disabled=""/.test(radio[1]),
		}));
		groups.set(start[1], radios);
	});
	return groups;
}

const render = (element: ReactElement) => renderToStaticMarkup(element);
const ignore = () => {};
const everyPermission: readonly RoomsPermission[] = SESSION_CONTENT.declaration.permissions;
/** `values` with every prerequisite they name, so the picker raises no
 * dependency warning (which needs the browser provider to render). */
function withPrerequisites(values: readonly RoomsPermission[]): RoomsPermission[] {
	const held = [...values];
	for (let index = 0; index < held.length; index += 1) {
		const prerequisite = ROOMS_PERMISSIONS[held[index]].prerequisite;
		if (prerequisite != null && !held.includes(prerequisite)) held.push(prerequisite);
	}
	return held;
}
const chosen = (radios: readonly Radio[] | undefined) =>
	radios?.filter((radio) => radio.checked).map((radio) => radio.label);

Deno.test("a choice is an HTML radio input in a group the question's label names", () => {
	const markup = render(
		createElement(Choices, {
			labelledBy: "question",
			children: [
				createElement(Choice, {
					key: "one",
					name: "q",
					checked: true,
					onChange: ignore,
					children: createElement("strong", null, "One"),
				}),
				createElement(Choice, {
					key: "two",
					name: "q",
					checked: false,
					disabled: true,
					onChange: ignore,
					children: createElement("strong", null, "Two"),
				}),
			],
		}),
	);
	assertEquals(markup.match(/role="radiogroup"/g)?.length, 1);
	assertEquals(markup.match(/type="radio"/g)?.length, 2);
	assertEquals(radioGroups(markup).get("question"), [
		{ label: "One", checked: true, disabled: false },
		{ label: "Two", checked: false, disabled: true },
	]);
});

Deno.test("the ceiling question chooses the answer it holds, and closes every limit when none can be passed on", () => {
	const ask = (available: readonly RoomsPermission[] | undefined) =>
		[
			...radioGroups(render(createElement(CeilingQuestion, {
				label: "Manage",
				words: { none: "", within: "", all: "", custom: "" },
				answer: { ...NO_CEILING, mode: "within" },
				permissions: everyPermission,
				available,
				disabled: false,
				onChange: ignore,
			}))).values(),
		][0];
	const open = ask(everyPermission);
	assertEquals(open?.map((radio) => radio.label), [
		text.ceilingNone,
		text.ceilingWithin,
		text.ceilingAll,
		text.custom,
	]);
	assertEquals(chosen(open), [text.ceilingWithin]);
	assertEquals(open?.every((radio) => !radio.disabled), true);
	const closed = ask(undefined);
	assertEquals(closed?.map((radio) => radio.disabled), [false, true, true, true]);
});

Deno.test("an allowance answers none, a count or no limit, and only a count opens its box", () => {
	const markup = (answer: AllowanceAnswer) =>
		render(createElement(Allowance, {
			id: "guests",
			label: "Guests",
			words: {
				none: ["None", ""],
				count: ["Some", ""],
				unlimited: ["Unlimited", ""],
				box: "Guests",
				fewer: "Fewer",
				more: "More",
				refused: "refused",
			},
			answer,
			max: 9,
			onChange: ignore,
		}));
	for (const [allowed, name] of [[0, "None"], [3, "Some"], [null, "Unlimited"]] as const) {
		const answer = answerAllowing(allowed);
		assertEquals(allowanceOf(answer), allowed);
		assertEquals(chosen(radioGroups(markup(answer)).get("guestsLabel")), [name]);
		assertEquals(markup(answer).includes('id="guests"'), allowed === 3);
	}
	for (const [count, fits] of [[1, true], [9, true], [10, false], [0, false], [1.5, false], [NaN, false]] as const) {
		assertEquals(allowanceFits({ mode: "count", count }, 9), fits, `a count of ${count}`);
	}
	// Another answer keeps what was typed, and a count it does not use cannot refuse it.
	assertEquals(allowanceFits({ ...NO_ALLOWANCE, count: NaN }, 9), true);
});

Deno.test("each permission group chooses the preset its permissions match, and custom when they match none", () => {
	for (const [name, preset] of Object.entries(SESSION_CONTENT.presets)) {
		const values: readonly RoomsPermission[] = preset.values;
		const groups = [
			...radioGroups(render(createElement(PermissionFields, {
				value: withPrerequisites(values),
				ceiling: everyPermission,
				onChange: ignore,
			}))).values(),
		];
		const answered = groups.find((radios) => radios.some((radio) => radio.label === preset.label));
		assertEquals(chosen(answered), [preset.label], `preset ${name}`);
		// A group holding nothing says nothing, so an empty preset has no words in the summary.
		assertEquals(permissionSummary(values).includes(preset.label), values.length > 0, `summary of preset ${name}`);
	}
	// One permission of a group with its prerequisites, where no preset of
	// that group holds exactly what the group then holds.
	const presets = Object.values(SESSION_CONTENT.presets);
	const loose = Object.entries(SESSION_CONTENT.groups).flatMap(([group, fields]) => {
		const members: readonly RoomsPermission[] = fields;
		return members.map((field) => ({ group, field, held: withPrerequisites([field]) })).filter(({ held }) => {
			const inGroup = held.filter((permission) => members.includes(permission));
			return !presets.some((preset) => {
				const values: readonly RoomsPermission[] = preset.values;
				return preset.group === group && values.length === inGroup.length &&
					inGroup.every((permission) => values.includes(permission));
			});
		});
	})[0];
	assertEquals(loose != null, true, "every lone permission completes a preset, so custom has no case here");
	if (loose == null) return;
	const groupPresets: readonly string[] = presets.filter((preset) => preset.group === loose.group).map((preset) =>
		preset.label
	);
	const custom = [
		...radioGroups(render(createElement(PermissionFields, {
			value: loose.held,
			ceiling: everyPermission,
			onChange: ignore,
		}))).values(),
	].find((radios) => radios.some((radio) => groupPresets.includes(radio.label)));
	assertEquals(chosen(custom), [text.custom]);
});

Deno.test("a preset beyond the ceiling is offered but closed, and custom stays open", () => {
	// With no ceiling, a preset that grants anything is beyond it, and a group's
	// empty preset is the one an empty value matches.
	const groups = [
		...radioGroups(render(createElement(PermissionFields, { value: [], ceiling: [], onChange: ignore })))
			.values(),
	];
	const presets = Object.values(SESSION_CONTENT.presets);
	for (const [group] of Object.entries(SESSION_CONTENT.groups)) {
		const own = presets.filter((preset) => preset.group === group);
		const labels: readonly string[] = own.map((preset) => preset.label);
		const radios = groups.find((candidate) => candidate.some((radio) => labels.includes(radio.label)));
		assertEquals(radios?.map((radio) => radio.disabled), [...own.map((preset) => preset.values.length > 0), false]);
		const empty = own.find((preset) => preset.values.length === 0);
		assertEquals(chosen(radios), [empty?.label ?? text.custom], `group ${group}`);
	}
});

/** Every mark in `markup` (checkbox or radio) in order, named by its words, with
 * whether it takes a change: `offered`, `busy` while its form sends, or
 * `disabled`. */
function marks(markup: string): { label: string; state: ReturnType<typeof pressStateOf> }[] {
	return [...markup.matchAll(/(<input[^>]*>)<span>(?:<strong>)?([^<]*)/g)].map((mark) => ({
		label: mark[2],
		state: pressStateOf(tagAttributes(mark[1])),
	}));
}
const statesOf = (drawn: ReturnType<typeof marks>, label: string) =>
	drawn.filter((mark) => mark.label === label).map((mark) => mark.state);

Deno.test("a mark beyond the ceiling stays barred while its form sends, and an allowed one is held", () => {
	const drawn = marks(
		render(createElement(PermissionFields, { value: [], ceiling: ["history"], busy: true, onChange: ignore })),
	);
	assertEquals(statesOf(drawn, text.history), ["busy"], "an allowed checkbox is held");
	assertEquals(statesOf(drawn, text.readFile), ["disabled"], "a checkbox beyond the ceiling stays barred");
	for (const preset of Object.values(SESSION_CONTENT.presets)) {
		assertEquals(statesOf(drawn, preset.label), [preset.values.length > 0 ? "disabled" : "busy"], preset.label);
	}
	assertEquals(statesOf(drawn, text.custom), ["busy", "busy"], "custom is always in reach, so it is held");
});

Deno.test("a ceiling row that cannot be passed on stays barred while its form sends", () => {
	const drawn = marks(render(createElement(CeilingQuestion, {
		label: "Manage",
		words: editWords,
		answer: NO_CEILING,
		permissions: everyPermission,
		available: undefined,
		busy: true,
		disabled: false,
		onChange: ignore,
	})));
	assertEquals(drawn.map((mark) => mark.state), ["busy", "disabled", "disabled", "disabled"]);
});
