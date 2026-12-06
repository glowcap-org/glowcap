// Finishing a name somebody is part-way through typing.
//
// Two patterns live in this page and they answer different questions. A value
// too long to type is picked from a menu: the join card's address hangs one off
// its own mark, because forty characters of address is not something anybody
// retypes. A value short enough to type is finished as it is typed, which is
// this, and which the composer already does for commands, people, rooms and
// emoji inside a message.
//
// This is that second pattern for a field whose whole value is the name: the
// rail's two panels, the join card's room, and the archive card's member. It
// draws in the composer's own
// completion clothes, because a reader who has finished a name in the message
// field has already learned this list, and one thing that looks the same in two
// places is cheaper than two that look nearly alike.
//
// What it is not is a set to choose from. Every field using it names something
// that may not exist yet, a room is made by opening it, so what is typed
// always wins, nothing is picked until the reader walks to it, and Enter with
// nothing picked still submits the words in the field.

import type { KeyboardEvent, ReactNode } from "react";
import { useState } from "react";
import { rank } from "./complete.ts";

/** How many names a field offers at once. These come from what a directory
 * advertises and who it says is reachable, both somebody else's to size, and a
 * reader is part-way through naming one of them. */
const OFFERS = 8;

/** What the list reads of a key press. */
type SuggestKey = Pick<KeyboardEvent, "key" | "shiftKey" | "preventDefault" | "stopPropagation">;

interface Suggest {
	/** Spread onto the input: what it is, whether the list is up, and which row
	 * it is standing on. */
	aria: {
		role?: "combobox";
		"aria-autocomplete"?: "list";
		"aria-expanded"?: boolean;
		"aria-controls"?: string;
		"aria-activedescendant"?: string;
	};
	/** Spread onto the input too. The list finishes what is being typed, so it
	 * stands only while the field has the caret. */
	caret: { onFocus: () => void; onBlur: () => void };
	/** Give this the keydown first. True means the list answered the key and the
	 * field should not: the arrows walk it, Escape puts it down, and Enter
	 * means something different while a row is picked. */
	keyDown: (event: SuggestKey) => boolean;
	/** Call when the value changes by typing, which steps out of the list so the
	 * next Enter is about the words in the field rather than a row picked before
	 * them, and offers again a list Escape put down. */
	typed: () => void;
	/** The list itself, or null when there is nothing to offer. Render it inside
	 * whatever decides the field has focus, since a list rendered outside can put
	 * its own field away on the way to being pressed. That ancestor is also what
	 * places it: the list wears `suggest-pop`, and the `field-offers` or
	 * `rail-offers` layer it is rendered in hangs it off the box it belongs to. */
	list: ReactNode;
}

/** The names a field offers for what it holds, `said`, lowercased: those
 * that start with it, then those that hold it. A name already typed in full
 * offers nothing: this is a way past typing, and once there is nothing left
 * to save it is only something in the way. An empty field is the same case
 * from the other end, since a list standing open on arrival would cover the
 * field before the reader had said anything. Reading what a directory carries
 * is the rail's job, and the rail lists it. Only a list of `commands` opens on
 * the sigil alone, whole. */
export function offered(offers: readonly string[], said: string, commands: boolean): string[] {
	return (said === "" && !commands ? [] : offers)
		.map((name) => ({ name, at: rank(name, said) }))
		.filter(({ name, at }) => at !== Infinity && name.toLowerCase() !== said)
		.sort((a, b) => a.at - b.at || a.name.localeCompare(b.name))
		.slice(0, commands ? undefined : OFFERS)
		.map(({ name }) => name);
}

/** The row a list of `count` stands on, where -1 is none: the one walked to,
 * or in a list of commands the first until another is, as the composer's own
 * command list stands. A command is one of a closed set, so a half-typed name
 * is never what a reader means to send. */
export function standingRow(picked: number, count: number, commands: boolean): number {
	return Math.min(commands ? Math.max(picked, 0) : picked, count - 1);
}

/** Whether a press of `key` takes the row the list stands on. Enter does in
 * every list, and Tab also does in a list of commands, as in the composer's. */
export function takesRow(key: string, shift: boolean, commands: boolean): boolean {
	return key === "Enter" || (commands && key === "Tab" && !shift);
}

/** One offered name as its row draws it, with what it does when that is known. */
export function SuggestRow(
	{ id, name, hint, sigil, picked, onPick, onTake }: {
		id: string;
		name: string;
		hint: string | undefined;
		sigil: string;
		picked: boolean;
		onPick: () => void;
		onTake: () => void;
	},
) {
	return (
		<button
			id={id}
			type="button"
			role="option"
			tabIndex={-1}
			aria-selected={picked}
			// One phrase for software that reads the text, as the composer's own
			// list says its rows.
			aria-label={hint == null ? undefined : `${sigil}${name}, ${hint}`}
			className={picked ? "complete-row picked" : "complete-row"}
			// Caught before the caret moves, so picking never blurs the field it
			// is filling.
			onMouseDown={(event) => event.preventDefault()}
			onMouseEnter={onPick}
			onClick={onTake}
		>
			<span className="complete-label">{sigil}{name}</span>
			{hint != null && <span className="complete-hint">{hint}</span>}
		</button>
	);
}

export function useSuggest(
	{ id, label, offers, hints, commands = false, value, sigil, held = false, onTake }: {
		/** The field's own id. The list and its rows are named from it. */
		id: string;
		/** What the field is, for a reader who has only the list. */
		label: string;
		/** Names this field can finish. Absent offers nothing and costs nothing. */
		offers?: readonly string[];
		/** What each offered name does, said after it on its row. */
		hints?: ReadonlyMap<string, string>;
		/** Whether the offers are commands and the field has begun one. The
		 * sigil alone then lists every command, uncut, as the composer's own
		 * command list does, since that is how a reader learns what they can do,
		 * and the list stands on its first row (`standingRow`). */
		commands?: boolean;
		value: string;
		/** The mark the rows wear, so an offered name looks like the named things
		 * already on the page. */
		sigil: string;
		/** The field's form is in flight, so the field holds its value: it shows
		 * no list and takes no name. */
		held?: boolean;
		/** Take this name into the field. Refocusing is the caller's, because only
		 * it knows which element the caret belongs to. */
		onTake: (name: string) => void;
	},
): Suggest {
	const [picked, setPicked] = useState(-1);
	const [caret, setCaret] = useState(false);
	const [down, setDown] = useState(false);
	const said = value.trim().toLowerCase();
	// A field without the caret has nobody typing in it, and a held field's
	// value is the one its form is sending, so neither finishes anything.
	const matches = caret && !down && !held ? offered(offers ?? [], said, commands) : [];
	const listing = matches.length > 0;
	// A field that can finish names says so for as long as it can, rather than
	// only while its list is up. The two are different claims: one is what this
	// control is, the other is what it is doing, and a screen reader that hears
	// the first change on every keystroke announces a new control each time.
	const completing = (offers ?? []).length > 0;
	// Clamped rather than repaired after the fact, so there is never a render in
	// which the pick points past the end of the list it belongs to.
	const pick = standingRow(picked, matches.length, commands);
	const take = (name: string) => {
		onTake(name);
		setPicked(-1);
	};
	return {
		aria: completing
			? {
				role: "combobox",
				"aria-autocomplete": "list",
				"aria-expanded": listing,
				// Named only while it stands: pointing at an element that is not
				// there is a dangling reference, and a reader following it lands
				// nowhere.
				...(listing ? { "aria-controls": id + "Offers" } : {}),
				...(listing && pick >= 0 ? { "aria-activedescendant": `${id}Offer-${pick}` } : {}),
			}
			: {},
		caret: { onFocus: () => setCaret(true), onBlur: () => setCaret(false) },
		typed: () => {
			setPicked(-1);
			setDown(false);
		},
		keyDown: (event) => {
			if (!listing) return false;
			// The arrows walk the names and wrap, so the last is one press from the
			// first. The composer's list uses the same keys and behavior.
			if (event.key === "ArrowDown" || event.key === "ArrowUp") {
				event.preventDefault();
				const step = event.key === "ArrowDown" ? 1 : -1;
				const from = pick < 0 ? (step === 1 ? -1 : 0) : pick;
				setPicked((from + step + matches.length) % matches.length);
				return true;
			}
			if (event.key === "Escape") {
				// A step back rather than a way out: the list goes down and the panel
				// and the words stay standing. Held from the window, which reads the
				// same press as "leave this screen", and from a dialog the field sits
				// in, which would close on it.
				event.preventDefault();
				event.stopPropagation();
				setPicked(-1);
				setDown(true);
				return true;
			}
			if (pick < 0) return false;
			if (takesRow(event.key, event.shiftKey, commands)) {
				// Take the name and stop. The second Enter is what submits: filling
				// and submitting on one press would open a room from a row just
				// arrived at, or run a command before its argument is typed.
				event.preventDefault();
				take(matches[pick]);
				return true;
			}
			return false;
		},
		list: listing
			? (
				<div id={id + "Offers"} className="complete-pop suggest-pop" role="listbox" aria-label={label}>
					{matches.map((name, i) => (
						<SuggestRow
							key={name}
							id={`${id}Offer-${i}`}
							name={name}
							hint={hints?.get(name)}
							sigil={sigil}
							picked={i === pick}
							onPick={() => setPicked(i)}
							onTake={() => take(name)}
						/>
					))}
				</div>
			)
			: null,
	};
}
