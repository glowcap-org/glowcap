// A receipt this window listed that another window released or ended leaves
// this window's card once, as handled there. It is never labeled a change
// that may not have gone through, and an unsent one stops being named.
import { assertEquals } from "../../assert.ts";
import { fakeHandle, linkedWorkspace } from "../../support/managed_link.ts";
import { viewer } from "../../support/managed_viewer.ts";
import type { RoomsManagedCommand } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import type { EffectView } from "../../../web/ui/session/managed/model.ts";
import { type Ended, endedRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { actVerdicts, type EndedSaid } from "../../../web/ui/session/managed/open_changes.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { recoveryEnded } from "../../../lib/text/recovery_names.ts";

const say = ["held", 1, "say", ["garden", "words kept"]];
const handled = refusalText(new LocalRefusal("change-elsewhere"));

/** Each change `session` ends, by verdict. */
function hear(session: ManagedRoomsSession): [string, Ended["verdict"]][] {
	const heard: [string, Ended["verdict"]][] = [];
	session.effects.onEnded((id, ended) => heard.push([id, ended.verdict]));
	return heard;
}

/** One session two windows reach, holding `id` as `status` until a window
 * releases it. */
function shared(id: string, status: string) {
	let open: EffectView[] = [{ operation: id, status, resumable: false, released: false }];
	const { workspace } = linkedWorkspace("shared", [], {
		effects: () => Promise.resolve(open),
		recoverEffect: () =>
			Promise.resolve(
				open.length === 0 ? null : {
					status: () => Promise.resolve(status),
					originalIntent: () => say,
					release: () => {
						open = [];
						return Promise.resolve("released");
					},
					free() {},
				},
			),
	});
	return { workspace, read: () => open };
}

Deno.test("an unsent send another window let go leaves this window's card once, as handled there", async () => {
	const { workspace, read } = shared("reloaded", "unsent");
	const here = viewer(workspace);
	const there = viewer(workspace);
	await Promise.all([here.start(), there.start()]);
	await Promise.all([here.effects.restore(), there.effects.restore()]);
	here.effects.listed.inventory(read());
	const heard = hear(here);
	const said: [string, EndedSaid][] = [];
	const card = actVerdicts(here.effects, (id, ended) => said.push([id, ended]));
	card.show([["reloaded", "A change"]], () => "unused");
	await there.releaseOperation("reloaded");
	here.effects.listed.inventory(read());
	here.effects.listed.inventory(read());
	assertEquals([heard, said, [...here.effects.unsent.entries()]], [
		[["reloaded", "elsewhere"]],
		[["reloaded", { words: recoveryEnded("A change", handled), committed: false }]],
		[],
	]);
	card.stop();
	await Promise.all([here.close(), there.close()]);
});

Deno.test("a held send another window let go ends here as handled there, not as maybe sent", async () => {
	const { workspace, read } = shared("held", "failed");
	const here = viewer(workspace);
	await here.start();
	await here.perform("held", () =>
		Promise.resolve(fakeHandle<RoomsManagedCommand>({
			local: false,
			submit: () => Promise.resolve({ status: "unknown" }),
			status: () => Promise.resolve("failed"),
			originalIntent: () => say,
			release: () => Promise.resolve("released"),
			free() {},
		}))).catch(() => {});
	here.effects.listed.inventory(read());
	const heard = hear(here);
	const there = viewer(workspace);
	await there.start();
	await there.releaseOperation("held");
	here.effects.listed.inventory(read());
	assertEquals([heard, here.pending], [[["held", "elsewhere"]], []]);
	await Promise.all([here.close(), there.close()]);
});

Deno.test("letting go a listed receipt another window already let go ends it as handled there", async () => {
	const { workspace } = shared("reloaded", "unsent");
	const here = viewer(workspace);
	const there = viewer(workspace);
	await Promise.all([here.start(), there.start()]);
	await Promise.all([here.effects.restore(), there.effects.restore()]);
	const heard = hear(here);
	await there.releaseOperation("reloaded");
	await here.releaseOperation("reloaded");
	assertEquals(
		[heard, [...here.effects.unsent.entries()], refusalText(endedRefusal({ verdict: "elsewhere" }))],
		[[["reloaded", "elsewhere"]], [], handled],
	);
	await Promise.all([here.close(), there.close()]);
});

Deno.test("a receipt this window lets go itself ends with its own verdict", async () => {
	const { workspace, read } = shared("reloaded", "unsent");
	const here = viewer(workspace);
	await here.start();
	await here.effects.restore();
	here.effects.listed.inventory(read());
	const heard = hear(here);
	await here.releaseOperation("reloaded");
	here.effects.listed.inventory(read());
	assertEquals(heard, [["reloaded", "not-sent"]]);
	await here.close();
});
