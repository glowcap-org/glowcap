// The controller choice the browser remembers for a Rooms session.

export type RoomsControllerSelection =
	| { readonly kind: "none" }
	| { readonly kind: "local" }
	/** An attached session's link is null until the session first answers.
	 * `unread` is why the last read of it failed for a reason other than a lost
	 * connection, and how to read it again. A lost connection reads it again by
	 * itself over the next one. */
	| {
		readonly kind: "attached";
		readonly sturdyref: string | null;
		readonly unread?: { readonly failure: unknown; readonly readAgain: () => Promise<void> };
	};

/** The session elsewhere that this browser is attached to. */
export type AttachedRoomsControllerSelection = Extract<RoomsControllerSelection, { kind: "attached" }>;
