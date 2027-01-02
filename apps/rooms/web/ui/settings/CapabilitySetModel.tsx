import { invariant } from "../../../lib/invariant.ts";
import {
	createContext,
	type ReactNode,
	useCallback,
	useContext,
	useEffect,
	useEffectEvent,
	useReducer,
	useRef,
} from "react";
import { holdingsSetChanged, holdingsSetSaved } from "../../../lib/text/operation_answers.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { OPS_CATALOG } from "../state/operations/catalog.ts";
import { formatOpsBundle, type OpsBundleDraft, parseOpsBundleDraft } from "../state/operations/bundle.ts";
import { type SessionActs, useSessionActs } from "../session/acts.ts";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import { useSessionPaused } from "../state/use_state.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { operationsLinksRefused } from "../../../lib/text/controls.ts";
import { useChangeGroup, useCommitSettling } from "../behavior/commitment.tsx";

interface CapabilitySetModel {
	readonly draft: OpsBundleDraft;
	/** The editor holds changes the server has not been told about. */
	readonly dirty: boolean;
	/** Switches and their capability URIs, or the whole set as text. Held here
	 * rather than in the form so a tab change does not throw away an edit. */
	readonly mode: "controls" | "text";
	readonly text: string;
	readonly loaded: boolean;
	readonly busy: boolean;
	readonly errors: readonly string[];
	/** Whether a form is drawn to show them. */
	showForm(): () => void;
	readonly notice: string;
	readonly retryPending: boolean;
	/** Why the kept set could not be read, or empty. What stands is the last
	 * set read, and until there is one the editor takes no change. */
	readonly unread: string;
	readonly rereading: boolean;
	/** Read the kept set again. */
	reread(): void;
	/** The capability whose URI is being entered, held here so the
	 * value card survives a tab change; `CapabilityValueEditor` draws it. */
	readonly editing: OperationsCapability | null;
	setDraft(draft: OpsBundleDraft): void;
	setError(error: string): void;
	edit(capability: OperationsCapability): void;
	stopEditing(): void;
	saveValue(capability: OperationsCapability, uri: string): void;
	setMode(mode: "controls" | "text"): void;
	setText(text: string): void;
	discard(): void;
	commit(draft: OpsBundleDraft): Promise<void>;
}

const CapabilitySetContext = createContext<CapabilitySetModel | null>(null);

export function useCapabilitySetModel(): CapabilitySetModel {
	const model = useContext(CapabilitySetContext);
	invariant(model != null, "the capability-set editor is outside its owner");
	return model;
}

/** The editor's whole state. Every field moves only through `capabilitySetReducer`,
 * so a save cannot be busy with stale errors and the text face cannot show a
 * bundle the switches have left behind. */
type CapabilitySetState = {
	draft: OpsBundleDraft;
	savedBundle: string;
	loaded: boolean;
	busy: boolean;
	errors: readonly string[];
	notice: string;
	unread: string;
	retryPending: boolean;
	editing: OperationsCapability | null;
	mode: "controls" | "text";
	text: string;
};

/** One transition of the editor. The reader's actions are verbs. The load
 * effect and the commit pipeline deliver outcomes. */
type CapabilitySetAction =
	| { kind: "bundle"; bundle: string }
	| { kind: "loadFailed"; message: string }
	| { kind: "mode"; mode: "controls" | "text" }
	| { kind: "text"; text: string }
	| { kind: "draft"; draft: OpsBundleDraft }
	| { kind: "error"; message: string }
	| { kind: "edit"; capability: OperationsCapability }
	| { kind: "stopEditing" }
	| { kind: "saveValue"; capability: OperationsCapability; uri: string }
	| { kind: "discard" }
	| { kind: "commitStarted" }
	| {
		kind: "commitSaved";
		result: Awaited<ReturnType<SessionActs["replaceOpsBundle"]>>;
		wanted: OpsBundleDraft;
	}
	| { kind: "commitFailed"; message: string }
	| { kind: "commitSettled" };

export const initialCapabilitySetState: CapabilitySetState = {
	draft: new Map(),
	savedBundle: "",
	loaded: false,
	busy: false,
	errors: [],
	notice: "",
	unread: "",
	retryPending: false,
	editing: null,
	mode: "controls",
	text: "",
};

/** The set as it stands on the face that is showing. */
function bundleShown(state: CapabilitySetState): string {
	if (state.mode === "controls") return formatOpsBundle(state.draft);
	try {
		return formatOpsBundle(parseOpsBundleDraft(state.text));
	} catch {
		// tolerant: text that is not a set yet is still the reader's change.
		return state.text;
	}
}

/** How the text face follows the rest. While the switches are showing, it
 * mirrors them. While it is showing itself, it keeps what the reader typed
 * unless `kept`, a set just read or saved, takes its place. */
function textFaceFollowing(state: CapabilitySetState, draft: OpsBundleDraft, kept: string | null = null): string {
	return state.mode === "controls" ? formatOpsBundle(draft) : kept ?? state.text;
}

/** What an edit leaves of the notice: that the saved links changed elsewhere
 * stands until the reader saves over them or lets the draft go. */
function noticeKept({ notice }: CapabilitySetState): string {
	return notice === holdingsSetChanged ? notice : "";
}

export function capabilitySetReducer(state: CapabilitySetState, action: CapabilitySetAction): CapabilitySetState {
	switch (action.kind) {
		case "bundle": {
			// A delivered bundle becomes baseline. A background delivery keeps the
			// reader's unsaved draft and says the held set moved instead.
			const dirty = state.loaded && bundleShown(state) !== state.savedBundle;
			const adopt = !dirty;
			const draft = adopt ? parseOpsBundleDraft(action.bundle) : state.draft;
			const notice = dirty && action.bundle !== state.savedBundle ? holdingsSetChanged : state.notice;
			return {
				...state,
				draft,
				savedBundle: action.bundle,
				errors: adopt ? [] : state.errors,
				notice,
				text: textFaceFollowing(state, draft, adopt ? action.bundle : null),
				unread: "",
				loaded: true,
			};
		}
		case "loadFailed":
			return { ...state, unread: action.message };
		case "mode":
			return {
				...state,
				mode: action.mode,
				text: action.mode === "controls" ? formatOpsBundle(state.draft) : state.text,
			};
		case "text":
			return { ...state, text: action.text, retryPending: false };
		case "draft":
			return {
				...state,
				draft: action.draft,
				text: textFaceFollowing(state, action.draft),
				retryPending: false,
				errors: [],
				notice: noticeKept(state),
			};
		case "error":
			return {
				...state,
				errors: action.message === "" ? [] : [action.message],
				notice: action.message === "" ? noticeKept(state) : state.notice,
			};
		case "edit":
			return { ...state, errors: [], notice: noticeKept(state), editing: action.capability };
		case "stopEditing":
			return { ...state, editing: null };
		case "saveValue": {
			const draft = new Map(state.draft);
			draft.set(action.capability, action.uri);
			return {
				...state,
				draft,
				text: textFaceFollowing(state, draft),
				retryPending: false,
				editing: null,
				errors: [],
				notice: noticeKept(state),
			};
		}
		case "discard":
			return {
				...state,
				draft: parseOpsBundleDraft(state.savedBundle),
				text: state.savedBundle,
				mode: "controls",
				errors: [],
				notice: "",
				retryPending: false,
			};
		case "commitStarted":
			return { ...state, busy: true, errors: [], notice: noticeKept(state), retryPending: false };
		case "commitSaved": {
			// A refused atomic replacement keeps the requested draft for repair.
			// Only its returned committed bundle becomes baseline.
			const clean = action.result.bundle === formatOpsBundle(action.wanted) &&
				action.result.failures.length === 0;
			const draft = action.result.failures.length === 0
				? parseOpsBundleDraft(action.result.bundle)
				: action.wanted;
			const notice = clean ? holdingsSetSaved : action.result.failures.length > 0 ? state.notice : "";
			return {
				...state,
				draft,
				savedBundle: action.result.bundle,
				errors: refusalsOf(action.result),
				retryPending: action.result.failures.length > 0,
				notice,
				text: textFaceFollowing(
					state,
					draft,
					action.result.failures.length === 0 ? action.result.bundle : null,
				),
				unread: "",
			};
		}
		case "commitFailed":
			return { ...state, errors: [action.message] };
		case "commitSettled":
			return { ...state, busy: false };
	}
}

/** Each access link the session refused, by name. */
function refusalsOf({ failures }: Awaited<ReturnType<SessionActs["replaceOpsBundle"]>>): string[] {
	return failures.map(({ capability, reason }) =>
		capability == null ? reason : `${OPS_CATALOG[capability].label}: ${reason}`
	);
}

export function CapabilitySetProvider({ children }: { children: ReactNode }) {
	const acts = useSessionActs();
	const [state, dispatch] = useReducer(capabilitySetReducer, initialCapabilitySetState);
	const loadGeneration = useRef(0);
	const committing = useRef(false);
	/** Whether the kept set changed while a commit ran. */
	const changed = useRef(false);
	const settling = useCommitSettling();
	const drawn = useRef(false);
	const showForm = useCallback(() => {
		drawn.current = true;
		return () => {
			drawn.current = false;
		};
	}, []);
	/** The reader left while the commit ran, so its refusal keeps no draft. */
	const leftBehind = useRef(false);
	const sayLate = useLateRefusal(operationsLinksRefused);
	const read = useRef<() => Promise<void>>(() => Promise.resolve());
	const rereading = useAsyncAction(() => read.current());

	useEffect(() => {
		let current = true;
		const load = () => {
			const generation = ++loadGeneration.current;
			return acts.readOpsBundle().then((bundle) => {
				if (!current || generation !== loadGeneration.current) return;
				dispatch({ kind: "bundle", bundle });
			}, (cause) => {
				if (!current || generation !== loadGeneration.current) return;
				dispatch({ kind: "loadFailed", message: refusalText(cause) });
			});
		};
		read.current = load;
		void load();
		// The explicit commit below owns its returned snapshot. Its own change
		// notification can arrive before that outcome and must not publish a
		// competing "saved bundle changed" notice over a partial refusal. The
		// set is read again after it, because another tab may have changed it.
		const stop = acts.watchOpsBundle(() => {
			if (committing.current) changed.current = true;
			else void load();
		});
		return () => {
			current = false;
			loadGeneration.current += 1;
			stop();
		};
	}, [acts]);

	// A read that failed while the session was away is made again on its return.
	const paused = useSessionPaused();
	const retryUnread = useEffectEvent(() => {
		if (state.unread !== "") void read.current();
	});
	useEffect(() => {
		if (!paused) retryUnread();
	}, [paused]);

	const dirty = state.loaded && bundleShown(state) !== state.savedBundle;
	const discard = () => {
		leftBehind.current = committing.current;
		dispatch({ kind: "discard" });
	};
	useChangeGroup("settings-capability-set", { dirty, discard, settling: settling.current });

	const commit = async (wanted: OpsBundleDraft): Promise<void> => {
		const running = settling.current();
		if (running != null) {
			await running;
			return;
		}
		committing.current = true;
		changed.current = false;
		settling.begin();
		loadGeneration.current += 1;
		dispatch({ kind: "commitStarted" });
		let refusals: readonly string[] = [];
		try {
			const result = await acts.replaceOpsBundle(formatOpsBundle(wanted));
			refusals = refusalsOf(result);
			dispatch({ kind: "commitSaved", result, wanted });
		} catch (cause) {
			refusals = [refusalText(cause)];
			dispatch({ kind: "commitFailed", message: refusals[0] });
		}
		committing.current = false;
		dispatch({ kind: "commitSettled" });
		const refused = refusals.length > 0;
		if (refused && (leftBehind.current || !drawn.current)) sayLate(refusals.join(" "));
		if (leftBehind.current) dispatch({ kind: "discard" });
		leftBehind.current = false;
		if (changed.current) void read.current();
		settling.finish(refused && drawn.current);
	};

	const model: CapabilitySetModel = {
		draft: state.draft,
		dirty,
		mode: state.mode,
		text: state.text,
		setMode: (mode) => dispatch({ kind: "mode", mode }),
		setText: (value) => dispatch({ kind: "text", text: value }),
		discard,
		loaded: state.loaded,
		busy: state.busy,
		errors: state.errors,
		showForm,
		notice: state.notice,
		retryPending: state.retryPending,
		unread: state.unread,
		rereading: rereading.busy,
		reread: () => void rereading.run(),
		editing: state.editing,
		setDraft: (next) => dispatch({ kind: "draft", draft: next }),
		setError: (message) => dispatch({ kind: "error", message }),
		edit: (capability) => dispatch({ kind: "edit", capability }),
		stopEditing: () => dispatch({ kind: "stopEditing" }),
		saveValue: (capability, uri) => dispatch({ kind: "saveValue", capability, uri }),
		commit,
	};

	return (
		<CapabilitySetContext.Provider value={model}>
			{children}
		</CapabilitySetContext.Provider>
	);
}
