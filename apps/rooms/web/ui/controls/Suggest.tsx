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
import { useLayoutEffect, useMemo, useRef, useState } from "react";
import { rank } from "../content/complete.ts";

/** How many names a field offers at once. These come from what a directory
 * advertises and who it says is reachable, both somebody else's to size, and a
 * reader is part-way through naming one of them. */
const OFFERS = 8;

/** What the list reads of a key press. */
type SuggestKey = Pick<KeyboardEvent, "key" | "preventDefault" | "stopPropagation">;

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
 * is the rail's job, and the rail lists it. */
export function offered(offers: readonly string[], said: string): string[] {
	return (said === "" ? [] : offers)
		.map((name) => ({ name, at: rank(name, said) }))
		.filter(({ name, at }) => at !== Infinity && name.toLowerCase() !== said)
		.sort((a, b) => a.at - b.at || a.name.localeCompare(b.name))
		.slice(0, OFFERS)
		.map(({ name }) => name);
}

/** The list owns scrolling. A pointer may be over a clipped row while
 * somebody scrolls, so only reveal a keyboard pick. Scrolling the row into
 * view through its ancestors can also move the field or dialog behind it. */
export function useCompletionPick(count: number, initial: 0 | -1, token: string | null = null) {
	const list = useRef<HTMLDivElement>(null);
	const [selection, setSelection] = useState<{ token: string | null; index: number; pointer: boolean } | null>(null);
	const reset = () => setSelection(null);
	// Reset before committing the new token, without remounting the input.
	if (selection && selection.token !== token) reset();
	// A roster can shrink between two arrow presses.
	const pick = Math.min(selection?.index ?? initial, count - 1);
	useLayoutEffect(() => {
		const box = list.current;
		if (!box || selection?.pointer || pick < 0) return;
		const row = box.children[pick] as HTMLElement;
		if (row.offsetTop < box.scrollTop) box.scrollTop = row.offsetTop;
		else if (row.offsetTop + row.offsetHeight > box.scrollTop + box.clientHeight) {
			box.scrollTop = row.offsetTop + row.offsetHeight - box.clientHeight;
		}
	}, [pick, selection?.pointer, token]);
	return {
		list,
		pick,
		reset,
		point: (index: number) => setSelection({ token, index, pointer: true }),
		step: (delta: number) => {
			const from = pick < 0 && delta < 0 ? 0 : pick;
			setSelection({ token, index: (from + delta + count) % count, pointer: false });
		},
	};
}

export function useSuggest(
	{ id, label, offers, value, sigil, held = false, onTake }: {
		/** The field's own id. The list and its rows are named from it. */
		id: string;
		/** What the field is, for a reader who has only the list. */
		label: string;
		/** Names this field can finish. Absent offers nothing and costs nothing. */
		offers?: readonly string[];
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
	const [caret, setCaret] = useState(false);
	const [down, setDown] = useState(false);
	const said = value.trim().toLowerCase();
	// A field without the caret has nobody typing in it, and a held field's
	// value is the one its form is sending, so neither finishes anything.
	const active = caret && !down && !held;
	const matches = useMemo(() => active && offers ? offered(offers, said) : [], [active, offers, said]);
	const listing = matches.length > 0;
	// A field that can finish names says so for as long as it can, rather than
	// only while its list is up. The two are different claims: one is what this
	// control is, the other is what it is doing, and a screen reader that hears
	// the first change on every keystroke announces a new control each time.
	const completing = (offers ?? []).length > 0;
	const { list, pick, reset, point, step } = useCompletionPick(matches.length, -1);
	const take = (name: string) => {
		onTake(name);
		reset();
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
			reset();
			setDown(false);
		},
		keyDown: (event) => {
			if (!listing) return false;
			// The arrows walk the names and wrap, so the last is one press from the
			// first. The composer's list uses the same keys and behavior.
			if (event.key === "ArrowDown" || event.key === "ArrowUp") {
				event.preventDefault();
				step(event.key === "ArrowDown" ? 1 : -1);
				return true;
			}
			if (event.key === "Escape") {
				// A step back rather than a way out: the list goes down and the panel
				// and the words stay standing. Held from the window, which reads the
				// same press as "leave this screen", and from a dialog the field sits
				// in, which would close on it.
				event.preventDefault();
				event.stopPropagation();
				reset();
				setDown(true);
				return true;
			}
			if (pick < 0) return false;
			if (event.key === "Enter") {
				// Take the name and stop. The second Enter is what submits: filling
				// and submitting on one press would open a room from a row just
				// arrived at.
				event.preventDefault();
				take(matches[pick]);
				return true;
			}
			return false;
		},
		list: listing
			? (
				<div
					ref={list}
					id={id + "Offers"}
					className="complete-pop suggest-pop"
					role="listbox"
					aria-label={label}
				>
					{matches.map((name, i) => (
						<CompletionOption
							key={name}
							id={`${id}Offer-${i}`}
							selected={i === pick}
							onPick={() => point(i)}
							onAccept={() => take(name)}
						>
							<span className="complete-label">{sigil}{name}</span>
						</CompletionOption>
					))}
				</div>
			)
			: null,
	};
}

/** Both a name field and the composer keep focus in the field. A list
 * appearing under a parked pointer must not take the keyboard's pick.
 * Touch scrolling also passes over options, but only a tap accepts one. */
export function CompletionOption({ id, label, selected, onPick, onAccept, children }: {
	id: string;
	label?: string;
	selected: boolean;
	onPick(): void;
	onAccept(): void;
	children: ReactNode;
}) {
	return (
		<button
			id={id}
			type="button"
			role="option"
			tabIndex={-1}
			aria-selected={selected}
			aria-label={label}
			className={selected ? "complete-row picked" : "complete-row"}
			onMouseDown={(event) => event.preventDefault()}
			onPointerMove={(event) => {
				if (!selected && event.pointerType !== "touch" && event.buttons === 0) onPick();
			}}
			onClick={onAccept}
		>
			{children}
		</button>
	);
}
