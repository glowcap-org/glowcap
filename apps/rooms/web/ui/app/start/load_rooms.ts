// Loads the Rust application, and keeps trying while its server is away.
import { invariant } from "../../../../lib/invariant.ts";
import { bootCodeMissing } from "../../../../lib/text/boot.ts";
import { loadApplication } from "../../rust/application.ts";
import { clearBootDelay, noteBootDelay } from "../../browser/opening_note.ts";
import type { PageBuild } from "../../browser/served_build.ts";

/** The retry rhythm: a lost build race resolves in one beat, a server
 * mid-rebuild in a few, and the ceiling keeps a long outage from hammering it.
 * After the slow mark the opening screen says what it is waiting on. */
const RETRY_FLOOR_MS = 500;
const RETRY_CEILING_MS = 5_000;
const SLOW_AFTER_MS = 4_000;

async function fetchApplication(): Promise<void> {
	const path = document.documentElement.dataset.roomsWasm;
	invariant(path != null, "the Rooms page has no application module");
	// A missing bindings chunk can reject before the larger download ends.
	const controller = new AbortController();
	try {
		await loadApplication(fetch(path, { signal: controller.signal }));
	} finally {
		controller.abort();
	}
}

/** `reload` is the way out the opening screen offers once the wait is slow. */
export async function loadRooms(build: PageBuild | null, reload: () => void): Promise<void> {
	let backoff = RETRY_FLOOR_MS;
	let slow = false;
	let ready = false;
	let reason: string | null = null;
	const notice = setTimeout(() => {
		slow = true;
		noteBootDelay(reason, reload);
	}, SLOW_AFTER_MS);
	try {
		while (!ready) {
			try {
				await fetchApplication();
				ready = true;
			} catch (error) {
				// Either the generated bindings or their Wasm can retire first.
				// A failed attempt owns one build check, even if both disappeared.
				const target = await build?.served();
				if (build != null && target != null && target !== build.current) build.reload(target, reload);
				console.error("rooms: the runtime did not come up, retrying:", error);
				reason = bootCodeMissing;
				if (slow) noteBootDelay(reason, reload);
				await new Promise((settle) => setTimeout(settle, backoff));
				backoff = Math.min(backoff * 2, RETRY_CEILING_MS);
			}
		}
	} finally {
		clearTimeout(notice);
		if (slow) clearBootDelay();
	}
}
