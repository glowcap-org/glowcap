// An act that needs a name in a directory asks for one where it was pressed,
// and goes on once the directory has it. Putting the question away ends the
// act and says nothing.
import { assert, assertEquals } from "../assert.ts";
import { fixture } from "../support/managed_controller.ts";
import * as store from "../../web/ui/store.ts";
import { NICK_TAKEN } from "../../lib/failure_data.ts";
import { failureSaid } from "../../lib/text/failure.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import type { RoomInfo } from "../../lib/directory_publications.ts";
import type { NameAsk } from "../../web/ui/store/projection.ts";

const LOBBY: RoomInfo = {
	id: "lobby-publication",
	name: "lobby",
	kind: "local",
	count: 1,
	origin: "",
	proof: "local",
	offers: "participant",
};

/** A page whose one directory has no name for its reader. */
function unnamed() {
	const f = fixture([LOBBY]);
	store.openDir(f.page.projection, f.id, f.route);
	f.current.intent.directories[0].nick = "";
	return f;
}

const joins = (f: ReturnType<typeof fixture>) =>
	f.controller.join({ address: "", room: "lobby" }, { kind: "exact", name: "" });
/** The question once the page shows it. */
async function asked(f: ReturnType<typeof fixture>): Promise<NameAsk> {
	for (let turn = 0; turn < 100; turn++) {
		const ask = f.page.projection.get().nameAsk;
		if (ask != null) return ask;
		await Promise.resolve();
	}
	throw new Error("no name was asked for");
}

const made = (f: ReturnType<typeof fixture>) => f.calls.filter(([name]) => name === "publicRoom");

Deno.test("joining a room with no name asks for one, and joins once it is taken", async () => {
	await using f = unnamed();
	const joining = joins(f);
	const ask = await asked(f);
	assert(ask.lead.includes("#lobby"), ask.lead);
	assertEquals(ask.why, "", "nothing was refused");
	assertEquals(made(f), [], "nothing is sent before there is a name");
	assertEquals(await f.controller.takeName(ask.directory, { kind: "exact", name: "ada" }), "");
	assertEquals(f.calls.at(-1), ["chooseDirectoryNickname", [f.id, "ada", "exact"]]);
	ask.named();
	assertEquals(await joining, { ok: true });
	assertEquals(f.page.projection.get().nameAsk, null);
	assertEquals(made(f).length, 1, "the join went on by itself");
});

Deno.test("a room picked by its name alone is opened to watch, with no name", async () => {
	await using f = unnamed();
	assertEquals(await f.controller.pickRoom(f.id, "lobby"), true);
	assertEquals(f.page.projection.get().nameAsk, null);
	assertEquals(made(f).length, 1);
});

Deno.test("putting the question away ends the join and says nothing", async () => {
	await using f = unnamed();
	const joining = joins(f);
	(await asked(f)).dismissed();
	assertEquals((await joining).ok, false);
	assertEquals(made(f), []);
	assertEquals(f.page.projection.get().toasts.length, 0, "a reader who left is told nothing");
	assertEquals(f.page.projection.get().nameAsk, null);
});

Deno.test("a name the directory refused is asked for again with its reason", async () => {
	await using f = unnamed();
	f.current.intent.directories[0].nick = "ada";
	const taken = new RoomsError(NICK_TAKEN, "ada");
	f.session.actions.registrationFailure = () => taken;
	const joining = joins(f);
	const ask = await asked(f);
	assertEquals(ask.why, failureSaid(NICK_TAKEN));
	ask.dismissed();
	assertEquals((await joining).ok, false);
});

Deno.test("a second act's question takes the place of the first", async () => {
	await using f = unnamed();
	const joining = joins(f);
	const first = await asked(f);
	const messaging = f.controller.startDm("bob");
	for (let turn = 0; turn < 100 && f.page.projection.get().nameAsk === first; turn++) await Promise.resolve();
	const second = await asked(f);
	assert(second !== first && second.lead.includes("bob"), second.lead);
	assertEquals((await joining).ok, false, "the first act ended");
	second.dismissed();
	assertEquals(await messaging, false, "and the second is given up quietly");
});
