// What a reader types into a running command. Keys gather while a call is out,
// so none is lost to a press already in flight, and the next call carries all
// of them that fit. A refused call drops what waited behind it, since the
// command did not take the keys before them, and the refusal says why.
import { useMemo } from "react";
import { MAX_CALL_BYTES } from "../../../../lib/generated/application_data.ts";
import type { ControlPress } from "../control.tsx";

/** The bytes `char`, one code point, takes in UTF-8. */
function utf8Bytes(char: string): number {
	const point = char.codePointAt(0) ?? 0;
	if (point < 0x80) return 1;
	if (point < 0x800) return 2;
	return point < 0x10000 ? 3 : 4;
}

/** The longest start of `text` one call carries, cut between code points,
 * and the rest. */
export function cutCall(text: string): [string, string] {
	let bytes = 0;
	let at = 0;
	for (const char of text) {
		bytes += utf8Bytes(char);
		if (bytes > MAX_CALL_BYTES) break;
		at += char.length;
	}
	return [text.slice(0, at), text.slice(at)];
}

/** A press typing goes through: it runs one call at a time and says why
 * the last one was refused. */
interface TypingPress {
	run(body: string): Promise<void>;
	readonly why: string;
}

/** How to type through `press`. */
export function typist(press: TypingPress): (typed: string) => void {
	let waiting = "";
	let sending = false;
	const send = async () => {
		sending = true;
		while (waiting !== "") {
			const [call, rest] = cutCall(waiting);
			waiting = rest;
			await press.run(call);
			if (press.why !== "") waiting = "";
		}
		sending = false;
	};
	return (typed) => {
		waiting += typed;
		if (!sending) void send();
	};
}

/** How to type through `press`, or null when there is nothing to type into. */
export function useTyping(press: ControlPress | null): ((typed: string) => void) | null {
	const owner = press?.owner;
	return useMemo(() => owner == null ? null : typist(owner), [owner]);
}
