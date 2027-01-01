// Closing a directory ends an introduction it is waiting for, and gives back an answer that comes late.
import { Ref, type Session } from "@glowcap/runtime";
import { Directory } from "../../../lib/peer/directory.ts";
import { assert } from "../../support/assert.ts";

const REGISTRATION = "11111111-1111-4111-8111-111111111111";

async function fixture() {
	const answer = Promise.withResolvers<Ref>();
	const sent = Promise.withResolvers<void>();
	const released: Ref[] = [];
	let sends = 0;
	const session = {
		serve: () => Promise.resolve(),
		fetch: () => Promise.resolve(Object.create(Ref.prototype)),
		host: { exporterFor: () => null },
		send: () => {
			sends++;
			sent.resolve();
			return answer.promise;
		},
		release: (ref: Ref) => released.push(ref),
		close: () => Promise.resolve(),
	} as unknown as Session;
	const directory = await Directory.connect("ocapn://fixture.tcp", () => Promise.resolve(session));
	return { directory, answer, sent: sent.promise, released, sends: () => sends };
}

Deno.test("a closed directory hands no late introduction to the caller and gives the reference back once", async () => {
	const { directory, answer, sent, released } = await fixture();
	const introduction = directory.introduceVia("bob", REGISTRATION).then(() => "introduced", () => "refused");
	await sent;
	await directory.close();
	assert(await introduction === "refused", "the caller received an introduction from a closed directory");
	const late = Object.create(Ref.prototype) as Ref;
	answer.resolve(late);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(released.filter((ref) => ref === late).length === 1, "the late introduction was not given back once");
});

Deno.test("a closed directory asks for no introduction", async () => {
	const { directory, answer, sends } = await fixture();
	await directory.close();
	const refused = await directory.introduceVia("bob", REGISTRATION).then(() => false, () => true);
	answer.resolve(Object.create(Ref.prototype));
	assert(refused && sends() === 0, "a closed directory still asked its peer for an introduction");
});
