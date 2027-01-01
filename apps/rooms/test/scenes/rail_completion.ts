// Naming a room in the rail's "+" panel, which finishes names the way the
// composer does.
//
// It refuses four broken builds: a field given no names to offer, a field
// that opens the room on the press that takes the name, a field whose
// combobox role comes and goes with its list, and an Escape that puts the
// panel away while its list stands. It does not reach two neighbouring states. The join card names
// a room through the same hook, and only its wiring, where the names come
// from, where the list hangs, is untested here, and "taking a name did not go
// anywhere" is read as the panel still standing rather than as the reader not
// moving, because at this point in the conversation the rail carries one room
// and going to it would land where the reader already is.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";

export async function run(tab: Page): Promise<void> {
	// ── Naming a room in the rail ────────────────────────────────────────
	// The composer is not the only place a name is typed. The rail's "+" panel
	// names a room too, and it finishes the same way from the same source the
	// directory advertises, so a reader who learned the list in one place has
	// not learned a second control on arriving at the other.
	//
	// Measured against a room this tab can already see rather than a name
	// written down here: what the directory carries at this point in the
	// conversation belongs to the conversation, and a proof that pinned it
	// would be checking its own arithmetic.
	{
		const known = await tab.evaluate(() =>
			document.querySelector("#roomList li .rname")?.textContent?.trim() ?? ""
		);
		if (known.length < 3) fail(`the rail carried no room to finish against, only ${JSON.stringify(known)}`);
		const start = known.slice(0, 2);
		await tab.click("#newRoomBtn");
		// Asked with nothing typed and no list up. A field that can finish names
		// says so for as long as it can, rather than only while its list stands:
		// the two are different claims, and software that reads the page aloud
		// announces a whole new control every time the first one changes.
		const idle = await tab.evaluate(() => {
			const field = document.getElementById("newRoomInput");
			return { role: field?.getAttribute("role") ?? "", open: field?.getAttribute("aria-expanded") ?? "" };
		});
		if (idle.role !== "combobox" || idle.open !== "false") {
			fail(`the rail field with no list up announced ${JSON.stringify(idle)}`);
		}
		await tab.type("#newRoomInput", start);
		await tab.waitForSelector("#newRoomOffers [role=option]", { timeout: 10_000 })
			.catch(() =>
				fail(`typing ${JSON.stringify(start)} in the rail offered no rooms, though ${known} starts with it`)
			);
		// The field says what it is and what it is doing, which is the composer's
		// own contract: one control that opens and closes, not a textbox that
		// turns into a combobox and back on every keystroke.
		const said = await tab.evaluate(() => {
			const field = document.getElementById("newRoomInput");
			return {
				role: field?.getAttribute("role") ?? "",
				open: field?.getAttribute("aria-expanded") ?? "",
				owns: field?.getAttribute("aria-controls") ?? "",
			};
		});
		if (said.role !== "combobox" || said.open !== "true" || said.owns !== "newRoomOffers") {
			fail(`the rail field with its list up announced ${JSON.stringify(said)}`);
		}
		// Escape puts the list down before anything else, with no row picked,
		// and leaves the panel and the words standing. Typing offers it again.
		await tab.press("#newRoomInput", "Escape");
		const put = await tab.evaluate(() => ({
			listed: document.getElementById("newRoomOffers") != null,
			open: document.getElementById("newRoom")?.classList.contains("show") ?? false,
		}));
		if (put.listed || !put.open) fail(`Escape over the rail's list left ${JSON.stringify(put)}`);
		await tab.press("#newRoomInput", "Backspace");
		await tab.type("#newRoomInput", start.slice(-1));
		await tab.waitForSelector("#newRoomOffers [role=option]", { timeout: 10_000 })
			.catch(() => fail("typing after Escape did not offer the rail's rooms again"));
		// Walking to a row and taking it fills the field with the whole name and
		// stops there. Enter belongs to the list; the press that submits is the
		// next one, so a row the reader has only just arrived at cannot open a
		// room on its own.
		//
		// Read as "the panel is still standing" rather than "the reader did not
		// move", because a name taken here may well be the room already open, and
		// then going would leave no mark to find. A panel that submitted has put
		// itself away, whatever it opened.
		await tab.press("#newRoomInput", "ArrowDown");
		await tab.press("#newRoomInput", "Enter");
		const standing = await tab.evaluate(() => ({
			open: document.getElementById("newRoom")?.classList.contains("show") ?? false,
			held: (document.getElementById("newRoomInput") as HTMLInputElement | null)?.value ?? "",
		}));
		if (!standing.open) fail("taking an offered room name submitted the rail panel instead of filling it");
		if (standing.held !== known) {
			fail(`taking the first offered room left the rail field as ${JSON.stringify(standing.held)}`);
		}
		await tab.fill("#newRoomInput", "");
		await tab.press("#newRoomInput", "Escape");
		await tab.press("#newRoomInput", "Escape");
	}
}
