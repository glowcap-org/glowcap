/** The composer owns the caret, dismissal and recall. Only the field and
 * its list need the highlighted row. */
export type ComposerState = {
	emojiOpen: boolean;
	focused: boolean;
	caret: number;
	/** Where the token whose list Escape put away begins, so the list stays
	 * down until another token does. */
	dismissedAt: number | null;
	/** The last sent line, in the field because Up recalled it. Down empties
	 * the field while the line is untouched. */
	recalled: string | null;
};

type ComposerAction =
	| { kind: "tray"; open: boolean }
	| { kind: "focused"; held: boolean }
	| { kind: "caret"; caret: number }
	| { kind: "dismissed"; at: number | null }
	| { kind: "recalled"; line: string | null };

export const initialComposerState: ComposerState = {
	emojiOpen: false,
	focused: false,
	caret: 0,
	dismissedAt: null,
	recalled: null,
};

export function composerReducer(state: ComposerState, action: ComposerAction): ComposerState {
	switch (action.kind) {
		case "tray":
			return { ...state, emojiOpen: action.open };
		case "focused":
			return { ...state, focused: action.held };
		case "caret":
			return { ...state, caret: action.caret };
		case "dismissed":
			return { ...state, dismissedAt: action.at };
		case "recalled":
			return { ...state, recalled: action.line };
	}
}
