import { invariant } from "../../../lib/invariant.ts";
import {
	createContext,
	type ReactNode,
	type RefObject,
	useContext,
	useEffect,
	useLayoutEffect,
	useReducer,
	useRef,
	useState,
} from "react";
import {
	capabilitySetMintedSaid,
	capabilitySetSaveTo,
	capabilitySetUriRefused,
	capabilityUriLabel,
} from "../../../lib/text/settings.ts";
import { holdingsSetChanged, holdingsSetSaved } from "../../../lib/text/operation_answers.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { Button } from "../Button.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { ModalHead } from "../ModalHead.tsx";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { OPS_CATALOG } from "../ops/catalog.ts";
import { formatOpsBundle, type OpsBundleDraft, opsBundleReady, parseOpsBundleDraft } from "../ops/bundle.ts";
import { type RoomsSessionController, useRoomsSession } from "../controller/session.ts";
import type { OperationsCapability } from "../application_data.ts";
import { useSessionPaused } from "../hooks.ts";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { operationsLinksRefused } from "../../../lib/text/controls.ts";
import { useChangeGroup, useCommitments } from "../commitment.tsx";
import { Input } from "../Input.tsx";
import { ModalForm } from "../ModalCard.tsx";

interface CapabilitySetModel {
	readonly draft: OpsBundleDraft;
	readonly savedBundle: string;
	/** The set as it stands in the editor, whichever face is showing. */
	readonly currentBundle: string;
	/** The editor holds changes the server has not been told about. Settings
	 * reads this to ask before closing over them. */
	readonly dirty: boolean;
	/** Switches and their capability URIs, or the whole set as text. Held here
	 * rather than in the form so a tab change does not throw away an edit. */
	readonly mode: "controls" | "text";
	readonly text: string;
	readonly loaded: boolean;
	readonly busy: boolean;
	readonly errors: readonly string[];
	/** Whether a form is drawn to show them. */
	readonly drawn: RefObject<boolean>;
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
export type CapabilitySetState = {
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
	| { kind: "edit"; capability: OperationsCapability | null }
	| { kind: "stopEditing" }
	| { kind: "saveValue"; capability: OperationsCapability; uri: string }
	| { kind: "discard" }
	| { kind: "commitStarted" }
	| {
		kind: "commitSaved";
		result: Awaited<ReturnType<RoomsSessionController["replaceOpsBundle"]>>;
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
				errors: action.result.failures.map(({ capability, reason }) =>
					capability == null ? reason : `${OPS_CATALOG[capability].label}: ${reason}`
				),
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

export function CapabilitySetProvider({ children }: { children: ReactNode }) {
	const session = useRoomsSession();
	const [state, dispatch] = useReducer(capabilitySetReducer, initialCapabilitySetState);
	const loadGeneration = useRef(0);
	const committing = useRef(false);
	const commitWork = useRef<Promise<void> | null>(null);
	const commitBarrier = useRef<PromiseWithResolvers<boolean> | null>(null);
	const commitFinished = useRef(false);
	const drawn = useRef(false);
	/** The reader left while the commit ran, so its refusal keeps no draft. */
	const leftBehind = useRef(false);
	const sayLate = useLateRefusal(operationsLinksRefused);
	const read = useRef<() => Promise<void>>(() => Promise.resolve());
	const rereading = useAsyncAction(() => read.current());

	useEffect(() => {
		let current = true;
		const load = () => {
			const generation = ++loadGeneration.current;
			return session.readOpsBundle().then((bundle) => {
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
		// competing "saved bundle changed" notice over a partial refusal.
		const stop = session.watchOpsBundle(() => committing.current ? undefined : load());
		return () => {
			current = false;
			loadGeneration.current += 1;
			stop();
		};
	}, [session]);

	// A read that failed while the session was away is made again on its return.
	const paused = useSessionPaused();
	const unread = useRef(false);
	unread.current = state.unread !== "";
	useEffect(() => {
		if (!paused && unread.current) void read.current();
	}, [paused]);

	const currentBundle = bundleShown(state);
	const dirty = state.loaded && currentBundle !== state.savedBundle;
	const discard = () => {
		leftBehind.current = committing.current;
		dispatch({ kind: "discard" });
	};
	// After a commit's final state lands, release the change group's settle.
	// `busy` falling is that render: the settled transition carries every
	// result field, so nothing arrives later that the group should wait for.
	useLayoutEffect(() => {
		if (state.busy || !commitFinished.current || commitBarrier.current == null) return;
		commitFinished.current = false;
		commitWork.current = null;
		const refused = state.errors.length > 0;
		if (refused && (leftBehind.current || !drawn.current)) sayLate(state.errors.join(" "));
		if (leftBehind.current) dispatch({ kind: "discard" });
		leftBehind.current = false;
		commitBarrier.current.resolve(refused && drawn.current);
		commitBarrier.current = null;
	}, [state.busy, state.errors]);
	useChangeGroup("settings-capability-set", {
		dirty,
		discard,
		settling: () => commitBarrier.current?.promise ?? null,
	});

	const commit = async (wanted: OpsBundleDraft): Promise<void> => {
		if (commitWork.current != null) return await commitWork.current;
		committing.current = true;
		commitFinished.current = false;
		commitBarrier.current = Promise.withResolvers<boolean>();
		loadGeneration.current += 1;
		dispatch({ kind: "commitStarted" });
		const work = (async () => {
			try {
				const requested = formatOpsBundle(wanted);
				const result = await session.replaceOpsBundle(requested);
				dispatch({ kind: "commitSaved", result, wanted });
			} catch (cause) {
				dispatch({ kind: "commitFailed", message: refusalText(cause) });
			} finally {
				committing.current = false;
				commitFinished.current = true;
				dispatch({ kind: "commitSettled" });
			}
		})();
		commitWork.current = work;
		await work;
	};

	const model: CapabilitySetModel = {
		draft: state.draft,
		savedBundle: state.savedBundle,
		currentBundle,
		dirty,
		mode: state.mode,
		text: state.text,
		setMode: (mode) => dispatch({ kind: "mode", mode }),
		setText: (value) => dispatch({ kind: "text", text: value }),
		discard,
		loaded: state.loaded,
		busy: state.busy,
		errors: state.errors,
		drawn,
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

/** The card for one capability's URI. Drawn inside Settings, beside
 * the form that opens it, so it stacks over Settings the way the other
 * settings cards do instead of standing in its place. */
export function CapabilityValueEditor() {
	const model = useCapabilitySetModel();
	return (
		<CapabilityValueModal
			capability={model.editing}
			draft={model.draft}
			onClose={model.stopEditing}
			onSave={model.saveValue}
		/>
	);
}

function CapabilityValueModal(
	{ capability, draft, onClose, onSave }: {
		capability: OperationsCapability | null;
		draft: OpsBundleDraft;
		onClose(): void;
		onSave(capability: OperationsCapability, uri: string): void;
	},
) {
	const commitments = useCommitments();
	const open = capability != null;
	const [showing, setShowing] = useState<OperationsCapability>(capability ?? "listeners");
	const [uri, setUri] = useState("");
	const [why, setWhy] = useState("");
	const dialog = useRef<HTMLDialogElement>(null);
	const field = useRef<HTMLInputElement>(null);
	const { held, onExited } = useHeldModal(open);
	// The field starts from the draft when the card opens. A draft read again
	// under the open card leaves what is being typed.
	const opening = useRef(draft);
	opening.current = draft;
	useLayoutEffect(() => {
		if (capability == null) return;
		setShowing(capability);
		setUri(opening.current.get(capability) ?? "");
		setWhy("");
	}, [capability]);
	useChangeGroup("settings-capability-value", {
		dirty: open && uri !== (draft.get(showing) ?? ""),
		discard: () => {
			setUri(draft.get(showing) ?? "");
			setWhy("");
		},
	});
	const requestClose = () => commitments.request(onClose, { only: ["settings-capability-value"] });
	useModalDialog(dialog, requestClose, field, open, onExited);
	if (!held) return null;
	const face = OPS_CATALOG[showing];
	const save = () => {
		if (!opsBundleReady(new Map([[showing, uri]]))) {
			setWhy(capabilitySetUriRefused);
			return;
		}
		onSave(showing, uri);
	};
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="capabilityValueTitle">
			<ModalForm
				onSubmit={(event) => {
					event.preventDefault();
					save();
				}}
			>
				<div className="modal-body">
					<ModalHead
						titleId="capabilityValueTitle"
						title={face.label}
						closeId="capabilityValueClose"
						onClose={requestClose}
					/>
					<p className="lead">{face.lead}</p>
					<div className="group well">
						<Field
							id="capabilityValueUri"
							label={capabilityUriLabel}
							hint={capabilitySetMintedSaid(face.flag)}
							said={why}
						>
							{(wiring) => (
								<Input
									ref={field}
									id={wiring.id}
									value={uri}
									{...addressField}
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
									onChange={(event) => {
										setUri(event.currentTarget.value);
										setWhy("");
									}}
								/>
							)}
						</Field>
					</div>
					<div className="actions" data-fill>
						<Button type="submit" size="large">{capabilitySetSaveTo}</Button>
					</div>
				</div>
			</ModalForm>
		</dialog>
	);
}
