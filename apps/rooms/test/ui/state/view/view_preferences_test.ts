// The view state is one record to the page and two keys in the browser: the
// theme under the key the website shares, everything else under the Rooms
// record. A refused record is said once and does not take the theme with it.

/// <reference lib="dom" />

import "../../../support/match_media.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { DEFAULT_ROOMS_VIEW_STATE, parseRoomsViewState } from "../../../../web/ui/state/view/view_state.ts";

const kept = new Map<string, string>();
Object.defineProperty(globalThis, "localStorage", {
	configurable: true,
	value: {
		getItem: (key: string) => kept.get(key) ?? null,
		setItem: (key: string, value: string) => void kept.set(key, value),
		removeItem: (key: string) => void kept.delete(key),
	},
});
const state = await import("../../../../web/ui/state/all.ts");
const { bindViewPreferences, THEME_KEY, VIEW_PREFERENCES_KEY } = await import(
	"../../../../web/ui/state/view/view_preferences.ts"
);
const { theme: _defaultTheme, ...defaultRecord } = DEFAULT_ROOMS_VIEW_STATE;

Deno.test("view preferences: the theme and the Rooms record are two keys, each written when it moves", () => {
	kept.clear();
	kept.set(THEME_KEY, "light");
	kept.set(VIEW_PREFERENCES_KEY, JSON.stringify({ ...defaultRecord, railOpen: !defaultRecord.railOpen }));
	const store = new state.RoomsStore();
	const stop = bindViewPreferences(store);
	assertEquals(store.get().theme, "light", "the theme from its own key");
	assertEquals(store.get().railOpen, !defaultRecord.railOpen, "the rail from the Rooms record");
	const record = kept.get(VIEW_PREFERENCES_KEY);
	store.set({ theme: "dark" });
	assertEquals(kept.get(THEME_KEY), "dark", "a moved theme is written under its key");
	assertEquals(kept.get(VIEW_PREFERENCES_KEY), record, "and the record is left as it was");
	store.set({ railOpen: defaultRecord.railOpen });
	assertEquals(kept.get(THEME_KEY), "dark", "a moved record leaves the theme key");
	assertEquals(
		JSON.parse(kept.get(VIEW_PREFERENCES_KEY) ?? "{}").railOpen,
		defaultRecord.railOpen,
		"and rewrites the record",
	);
	assertEquals(store.get().trouble.length, 0, "nothing to report");
	stop();
});

Deno.test("view preferences: a record of another shape is refused once and the theme is kept", () => {
	kept.clear();
	kept.set(THEME_KEY, "light");
	kept.set(VIEW_PREFERENCES_KEY, JSON.stringify({ ...defaultRecord, nope: 1 }));
	const store = new state.RoomsStore();
	const stop = bindViewPreferences(store);
	assertEquals(store.get().theme, "light", "the theme survives the refused record");
	assertEquals(store.get().railOpen, defaultRecord.railOpen, "the record's choices are the page's defaults");
	assertEquals(kept.has(VIEW_PREFERENCES_KEY), false, "the refused record is removed");
	assertEquals(store.get().trouble.length, 1, "said once");
	stop();
});

Deno.test("view preferences: a stored tab id nothing parses falls back to the default record", () => {
	kept.clear();
	kept.set(VIEW_PREFERENCES_KEY, JSON.stringify({ ...defaultRecord, railOpen: false, settingsTab: "nowhere" }));
	const store = new state.RoomsStore();
	const stop = bindViewPreferences(store);
	assertEquals(store.get().settingsTab, DEFAULT_ROOMS_VIEW_STATE.settingsTab, "the default tab");
	assertEquals(store.get().railOpen, defaultRecord.railOpen, "the whole stale record is refused");
	assertEquals(store.get().trouble.length, 1, "said once");
	stop();
});

Deno.test("view preferences: a browser that blocks storage keeps the defaults and says so when a choice is not kept", async () => {
	const { pageStorage } = await import("../../../../web/ui/browser/storage.ts");
	const blocked = pageStorage(() => {
		throw new DOMException("The operation is insecure.", "SecurityError");
	});
	const store = new state.RoomsStore();
	const stop = bindViewPreferences(store, blocked);
	assertEquals(store.get().theme, DEFAULT_ROOMS_VIEW_STATE.theme, "the page opens on its defaults");
	assertEquals(store.get().trouble.length, 0, "reading nothing is not trouble");
	store.set({ railOpen: !defaultRecord.railOpen });
	assertEquals(store.get().railOpen, !defaultRecord.railOpen, "the choice holds for this load");
	assertEquals(store.get().trouble.length, 1, "and the reader hears it was not kept");
	stop();
});

Deno.test("view preferences: an export with a damaged view is refused as any other bad file is", () => {
	let refused: unknown = null;
	try {
		parseRoomsViewState({ ...DEFAULT_ROOMS_VIEW_STATE, theme: "sepia" });
	} catch (error) {
		refused = error;
	}
	assert(LocalRefusal.is(refused, "not-export"), "the reader is told the file is not a Rooms export");
});
