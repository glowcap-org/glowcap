// Browser preferences carry presentation choices and no session authority.
// This is the whole of them: what a presentation export carries and an import
// restores. Where each is kept in the browser is the storage binding's
// decision (`view_preferences.ts`).
import * as z from "zod/mini";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import { OPERATIONS_CAPABILITIES, type OperationsCapability } from "../../../../lib/generated/application_data.ts";

export const ThemeSchema = z.enum(["light", "dark"]);
/** The Rooms page theme. */
export type Theme = z.infer<typeof ThemeSchema>;

export const RoomsViewStateSchema = z.strictObject({
	theme: ThemeSchema,
	notifyOn: z.boolean(),
	railOpen: z.boolean(),
	rosterOpen: z.boolean(),
	settingsTab: z.enum(["session", "holdings", "connection"]),
	opsPane: z.custom<OperationsCapability>((value) => (OPERATIONS_CAPABILITIES as readonly unknown[]).includes(value)),
	remembered: z.strictObject({ room: z.string(), address: z.string(), nick: z.string() }),
});
export type RoomsViewState = z.infer<typeof RoomsViewStateSchema>;
export type RoomsSettingsTab = RoomsViewState["settingsTab"];

export const DEFAULT_ROOMS_VIEW_STATE: RoomsViewState = {
	// Syrup is the first-visit face. A missing preference preserves that face.
	theme: "dark",
	notifyOn: false,
	railOpen: true,
	rosterOpen: true,
	settingsTab: "session",
	opsPane: "listeners",
	remembered: { room: "", address: "", nick: "" },
};

export function parseRoomsViewState(value: unknown): RoomsViewState {
	const parsed = z.safeParse(RoomsViewStateSchema, value);
	if (!parsed.success) throw new LocalRefusal("not-export", { cause: parsed.error });
	return parsed.data;
}
