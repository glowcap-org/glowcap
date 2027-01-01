// What the recovery card calls a change the session still holds.
import { assertEquals } from "../../../support/assert.ts";
import { recoverySubject, recoveryWords } from "../../../../lib/text/recovery_list.ts";

const place = (id: string) => (id === "room" ? "#garden" : null);

Deno.test("the card names a held change by what the reader did", () => {
	const long = "a".repeat(60);
	for (
		const [name, args, said] of [
			["say", ["room", "hello"], "Sending “hello” in #garden"],
			["say", ["room", long], `Sending “${"a".repeat(39)}…” in #garden`],
			["say", ["room", "", "[]", "", "act"], "Sending an agent a request in #garden"],
			["say", ["gone", "hello"], "Sending “hello”"],
			["setRoomSubject", ["room", "words"], "Changing the subject in #garden"],
			["kickRoomMember", ["room", "bo"], "Asking bo to leave in #garden"],
			["setManagedRoomPolicy", ["room", "listed"], "Changing room settings in #garden"],
			["setDraft", ["room", "typing"], "An earlier change"],
		] as const
	) assertEquals(recoverySubject(name, args, place), said);
});

Deno.test("the card gives a send's whole words only when its name cut them", () => {
	const long = "b".repeat(41);
	assertEquals(recoveryWords("say", ["room", long]), long);
	assertEquals(recoveryWords("say", ["room", "b".repeat(40)]), null);
	assertEquals(recoveryWords("editLine", ["room", long]), null);
});
