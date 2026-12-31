// One production viewer over explicit managed use: the accepted snapshot, the
// observation that keeps it current, and directory registration. Rust owns
// memberships, persistent authority, retained effect execution and physical
// storage. The link to a session elsewhere is `SessionLink`'s, and who hears
// of each change is `Changes`'s.
import { invariant } from "../../../../lib/invariant.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import type {
	RoomsManagedApplication,
	RoomsManagedObservation,
	RoomsManagedObservationRequest,
	RoomsManagedWorkspace,
} from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { ManagedAccess } from "./access/access.ts";
import { OWN_CONTROL } from "./access/held_control.ts";
import { type LinkClock, type ManagedLink, realClock } from "./link/link.ts";
import { type LinkPort, requireCurrent, type Stamp } from "./link/link_port.ts";
import { SessionLink } from "./link/session_link.ts";
import type { ManagedOperation } from "./changes/operation.ts";
import { ManagedReads } from "./link/reads.ts";
import { ManagedEffects } from "./changes/effects.ts";
import { Changes } from "./changes/changes.ts";
import { Committed } from "./changes/committed.ts";
import type { ReleaseEnd } from "./changes/release.ts";
import { directoryRegistration } from "./workspace_readiness.ts";
import { ManagedActions } from "./actions.ts";
import type { ActivityDelivery } from "./activity.ts";
import { ManagedActivityReading } from "./activity_reading.ts";
import { registerObservation } from "./link/observation_registration.ts";
import type { DialedLink } from "./link/relink.ts";
import { ManagedDrafts } from "./lines/drafts.ts";
import { ManagedOpenings } from "./rooms/openings.ts";
import { ManagedNavigation } from "./navigation.ts";
import { ManagedFollowing } from "./following.ts";
import { ManagedTyping } from "./lines/typing.ts";
import { ManagedSelection } from "./selection.ts";
import { confirmWorkspace, WorkspaceView } from "./workspace_view.ts";
import {
	type ConfirmedWorkspace,
	type DirectoryIntent,
	type ObservationView,
	type UseView,
	type WorkspaceSnapshot,
} from "./model.ts";
import { permitted } from "./permission.ts";
import type { RoomsPermission } from "../../../../lib/session_content_data.ts";
import { accessAnswers as text, savedControlSource } from "../../../../lib/text/access_answers.ts";
import { TrackedJobs } from "./changes/tracked_jobs.ts";

// New registrations and direct routes arrive on the workspace subscription.
const WORKSPACE_READINESS_WAIT_MS = 30_000;

/** What a press module holds of the session: reads that wait for the link
 * because nothing is sent yet, and `press`, the one way to send. A press has
 * no `Now` read, no `command`, and no completion of its own. What follows its
 * commit is `Committed`'s, handed to `press`'s completion. */
export type Door = Pick<
	ManagedRoomsSession,
	"current" | "readBeforeSending" | "candidateBeforeSending" | "request" | "press"
>;

/** What a press prepares its first send with, inside `press`. */
export interface Sending {
	command: ManagedRoomsSession["command"];
	perform: ManagedRoomsSession["perform"];
}

export class ManagedRoomsSession {
	readonly application: RoomsManagedApplication;
	readonly management: ManagedAccess;
	readonly actions: ManagedActions;
	readonly effects: ManagedEffects;
	readonly reads = new ManagedReads();
	readonly drafts: ManagedDrafts;
	readonly navigation: ManagedNavigation;
	readonly openings: ManagedOpenings;
	readonly typing: ManagedTyping;
	readonly following: ManagedFollowing;
	readonly selection: ManagedSelection;
	readonly #custody: RoomsManagedWorkspace;
	readonly #inFlight = new TrackedJobs();
	readonly #changes = new Changes(() => this.#stopped, (error) => this.#report(text.presentation, error));
	/** Observation loops of replaced links, which end on their own once their
	 * calls fail. */
	readonly #replaced = new TrackedJobs();
	#workspace: RoomsManagedWorkspace;
	readonly #link: SessionLink;
	readonly #port: LinkPort;
	readonly #view = new WorkspaceView();
	#observation: RoomsManagedObservation | null = null;
	#observationRequest: RoomsManagedObservationRequest | null = null;
	#observing: Promise<void> | null = null;
	#closing: Promise<void> | null = null;
	#presentation: (() => Promise<void>) | null = null;
	#receiver = new AbortController();
	get #stopped() {
		return this.#receiver.signal.aborted;
	}
	#observationFailure: unknown = null;
	#retryObservation = 0;
	#retryingUpdates = false;
	readonly #activity: ManagedActivityReading;
	readonly #report: (source: string, error: unknown) => void;
	/** What a press does once its change is committed. */
	readonly committed: Committed = new Committed(this, (source, error) => this.#report(source, error));
	readonly #clock: LinkClock;

	constructor(
		application: RoomsManagedApplication,
		workspace: RoomsManagedWorkspace,
		custody: RoomsManagedWorkspace,
		report: (source: string, error: unknown) => void,
		/** Whether this browser runs the session, dialing every directory
		 * itself, or is attached to one a process elsewhere runs. */
		readonly local = true,
		clock: LinkClock = realClock,
	) {
		this.#clock = clock;
		this.application = application;
		this.#workspace = workspace;
		this.#link = new SessionLink(
			application,
			{
				workspace: () => this.#workspace,
				probe: () => {
					const observation = this.#observation;
					invariant(observation != null, "a live link is probed only after its observation is registered");
					return this.#renew((cursor) => observation.poll(cursor))?.done ?? observation.poll();
				},
				lifetime: () => this.#receiver.signal,
				changed: () => this.#changes.changed(),
				install: (dialed, live) => this.#install(dialed, live),
				report,
				track: (job) => void this.#inFlight.track(job),
			},
			this,
			local,
			clock,
		);
		this.#port = this.#link.port;
		this.#custody = custody;
		this.management = new ManagedAccess(
			application,
			custody,
			(error) => report(text.management, error),
			() => this.#link.link?.probeIfSeen(),
		);
		this.effects = new ManagedEffects(this, {
			...this.#port,
			clock,
			stopped: () => this.#stopped,
			observationFailure: () => this.#observationFailure,
			change: () => this.#changes.count,
			changed: () => this.#changes.changed(),
			wait: (change, signal) => this.#changes.wait(change, signal),
			report,
		});
		this.actions = new ManagedActions(this, this.#port);
		this.drafts = new ManagedDrafts(this);
		this.navigation = new ManagedNavigation(
			this,
			() => this.#changes.changed(),
			(error) => report("conversation selection", error),
		);
		this.openings = new ManagedOpenings(
			this,
			() => this.#changes.changed(),
			(error) => report("conversation opening", error),
		);
		this.typing = new ManagedTyping(this.#port, clock);
		this.following = new ManagedFollowing(this.#port, () => this.permits("interactWorkspace"));
		this.selection = new ManagedSelection(application, custody, (task) => this.#inFlight.track(task));
		this.#report = report;
		this.#activity = new ManagedActivityReading({
			current: () => this.#port.current(),
			isCurrent: (stamp) => this.#port.isCurrent(stamp),
			overStamped: (stamp, call) => this.#port.overStamped(stamp, call),
			permits: (permission) => this.permits(permission),
			stopped: () => this.#stopped,
			change: () => this.#changes.count,
			wait: (change) => this.#changes.wait(change),
			changed: () => this.#changes.changed(),
			answered: () => this.#retryingUpdates = false,
			failed: (source, error) => this.#failed(source, error),
		});
	}
	/** Forwards `SessionLink.link`. */
	get link(): ManagedLink | null {
		return this.#link.link;
	}
	/** Read before sending. If the link stays away, the press ends with
	 * `session-unread`. A committed change uses the reads on `Committed`. */
	async request<T>(call: (workspace: RoomsManagedWorkspace) => Promise<T>): Promise<T> {
		await this.#port.ready("session-unread");
		return await this.#port.over((link) => call(link.workspace));
	}
	/** `request` for work under way whose owner handles a lost connection: it
	 * never waits for the link, so a follow-up to a sent change is never
	 * refused as if nothing was sent. */
	requestNow<T>(call: (workspace: RoomsManagedWorkspace) => Promise<T>): Promise<T> {
		return this.#port.over((link) => call(link.workspace));
	}
	/** Forwards `SessionLink.tells`. */
	linkTells(error: unknown): boolean {
		return this.#link.tells(error);
	}
	/** Forwards `SessionLink.ended`. */
	linkEnded(error: unknown): boolean {
		return this.#link.ended(error);
	}
	get resources() {
		return {
			effects: this.effects.resources,
			acquisitions: this.actions.resources,
			workers: this.#inFlight.size,
			reads: this.reads.active,
			typing: this.typing.resources,
			following: this.following.resources,
			listeners: this.#changes.listeners + this.#activity.listeners,
			waiters: this.#changes.waiters,
			observation: this.#observation != null,
			activity: this.#activity.open,
		};
	}
	/** A retained view can still be displayed while the link recovers.
	 * Only a confirmed view can establish readiness for another action. */
	get freshness() {
		if (this.#stopped) return "closed";
		const freshness = this.#view.freshness(this.#clock.now());
		if (freshness === "unavailable") return freshness;
		if (this.link?.live === false || this.#observationFailure != null) return "stale";
		return freshness;
	}
	/** Access was taken away, rather than paused or out of reach. */
	get withdrawn(): boolean {
		return this.freshness === "unavailable" && this.access.status !== "paused";
	}
	/** Last accepted display data. Check freshness before relying on it. */
	get current(): WorkspaceSnapshot | null {
		return this.#view.snapshot;
	}
	/** Whether a reload would drop what the person did: an edit with no write
	 * the session holds, or a change still being prepared or uploading. Everything else the
	 * session holds a record of is adopted again by the reloaded page. */
	get reloadLoses(): boolean {
		return this.drafts.reloadLoses || this.effects.reloadLoses;
	}
	get access(): UseView {
		return this.#view.access;
	}
	get pending(): readonly string[] {
		return this.effects.pending;
	}
	get recoverable(): readonly string[] {
		return this.effects.recoverable;
	}
	/** Why the workspace's updates stopped arriving, or null while they flow.
	 * Activity retries on the next change; `retryUpdates` retries both streams. */
	get updatesFailure(): unknown {
		return this.#observationFailure ?? this.#activity.failure;
	}
	/** A retry was asked and no stream has answered it yet. */
	get updatesRetrying(): boolean {
		return this.#retryingUpdates;
	}
	get pendingOperations(): Iterable<ManagedOperation> {
		return this.effects.pendingOperations;
	}
	permits(permission: RoomsPermission): boolean {
		return permitted(this.#view.access, permission);
	}
	/** Publish access and content together. Never retain a workspace across
	 * loss of read authority, including a delayed read from before the loss. */
	#received(next: ConfirmedWorkspace, install?: () => void): void {
		if (this.#stopped) throw new LocalRefusal("session-closed");
		this.#view.publish(next, this.drafts);
		this.drafts.endConflicts();
		this.#observationFailure = null;
		this.#retryingUpdates = false;
		if (install != null) install();
		else this.following.admitted();
		this.#changes.changed();
	}
	subscribe = (listener: () => void): () => void => this.#changes.subscribe(listener);
	onActivity(listener: (delivery: ActivityDelivery) => void | Promise<void>): () => void {
		return this.#activity.listen(listener);
	}
	acquisitionChanged(): void {
		this.#changes.changed();
	}
	/** Wake both update streams now rather than at the next change. */
	retryUpdates(): void {
		if (this.updatesFailure == null || this.#retryingUpdates) return;
		this.#retryingUpdates = true;
		this.#retryObservation++;
		this.#changes.changed();
	}
	bindPresentation(stop: () => Promise<void>): void {
		if (this.#presentation != null || this.#stopped) {
			invariant(false, "this viewer already has a presentation owner");
		}
		this.#presentation = stop;
	}
	/** Read the session for a press that has sent nothing yet. A read while
	 * the link is being replaced waits for the new one as `request` does, and
	 * ends with the link's refusal when none comes in time. Never after this
	 * press has sent: use `Committed`. */
	async readBeforeSending(): Promise<WorkspaceSnapshot> {
		if (this.#stopped) throw new LocalRefusal("session-closed");
		await this.#port.ready("session-unread");
		return await this.readNow();
	}
	/** Read the session over the link it has now, for work under way whose
	 * owner handles a lost connection. A read while the link is being replaced
	 * fails at once, so a follow-up to a sent change never waits and then ends
	 * as if nothing was sent. */
	async readNow(): Promise<WorkspaceSnapshot> {
		if (this.#stopped) throw new LocalRefusal("session-closed");
		if (this.access.status === "revoked") throw new LocalRefusal("access-changed");
		const link = this.#port.current();
		const withdrawal = this.#view.withdrawal;
		const snapshot: WorkspaceSnapshot = await this.#port.overStamped(link, () => link.workspace.snapshot());
		if (this.#stopped) throw new LocalRefusal("session-closed");
		requireCurrent(this.#port, link);
		if (withdrawal !== this.#view.withdrawal || this.#view.freshness(this.#clock.now()) === "unavailable") {
			throw new LocalRefusal("access-changed");
		}
		const accepted = this.#view.accept(snapshot, this.drafts);
		if (accepted === snapshot) {
			this.drafts.endConflicts();
			this.#changes.changed();
		}
		return accepted;
	}
	// A staged edit must not mutate the accepted projection before commitment.
	// One bounded candidate copy belongs to the gesture, then Rust serializes
	// its retained request. Observation reads never pay this copy.
	/** `readBeforeSending`, as a copy the press may edit. */
	async candidateBeforeSending(): Promise<WorkspaceSnapshot> {
		return structuredClone(await this.readBeforeSending());
	}
	/** `readNow`, as a copy the work under way may edit. */
	async candidateNow(): Promise<WorkspaceSnapshot> {
		return structuredClone(await this.readNow());
	}
	/** Wait until `original` registers the exact nickname chosen, or fails to.
	 * One that already failed is asked for again now. */
	async directoryRegistered(original: DirectoryIntent, signal?: AbortSignal): Promise<void> {
		const failure = () => this.actions.registrationFailure(original.id);
		if (failure() != null && !signal?.aborted) await this.actions.retryMembership(original.id);
		await this.whenReady(directoryRegistration(original, failure), "registration-unfinished", signal);
	}
	/** Observe the existing subscription until the original selection is usable. */
	async whenReady(
		ready: (snapshot: WorkspaceSnapshot | null) => boolean,
		timeout: "registration-unfinished" | "invite-route-pending",
		signal?: AbortSignal,
	): Promise<void> {
		const deadline = new AbortController();
		const cancelDeadline = this.#clock.after(WORKSPACE_READINESS_WAIT_MS, () => deadline.abort());
		const stop = signal ? AbortSignal.any([signal, deadline.signal]) : deadline.signal;
		try {
			while (!this.#stopped && !signal?.aborted) {
				const change = this.#changes.count;
				if (this.access.status === "revoked") throw new LocalRefusal("access-changed");
				if (this.#observationFailure != null) throw this.#observationFailure;
				if (deadline.signal.aborted) throw new LocalRefusal(timeout);
				if (this.freshness === "current" && ready(this.current)) return;
				const observation = this.#observation;
				const renewal = observation && this.link?.live !== false && this.#view.expired(this.#clock.now())
					? this.#renew((cursor) => this.#inFlight.track(this.#port.over(() => observation.poll(cursor))))
					: null;
				// A receive, relink or close can supersede a poll that never answers.
				await this.#changes.wait(change, stop);
				if (!stop.aborted && !this.#stopped && renewal && "error" in renewal) throw renewal.error;
			}
			if (this.#stopped) throw new LocalRefusal("session-closed");
		} finally {
			cancelDeadline();
		}
	}
	#renew(poll: (cursor: Uint8Array) => Promise<ObservationView>) {
		return this.#view.renew(this.#clock, poll, () => this.following.admitted(), () => this.#changes.changed());
	}
	initializeManagement(local: boolean, saved: readonly string[]): void {
		void this.#inFlight.track((async () => {
			if (local) {
				try {
					const control = await this.application.management();
					try {
						await this.management.hold(OWN_CONTROL, control, { kind: "saved" });
					} catch (error) {
						control.free();
						throw error;
					}
				} catch (error) {
					this.#report(text.management, error);
				}
			}
			await this.management.restore(saved, {
				current: () => true,
				report: (id, error) => this.#report(savedControlSource(id), error),
				probe: () => this.link?.probeIfSeen(),
			});
		})()).catch((error) => this.#report(text.management, error));
	}
	/** Observe the workspace, read it, and adopt what other tabs left. A page
	 * attached to a session elsewhere opens even when its link is lost on the
	 * way: the dial that loss starts observes and reads over the new link, and
	 * adoption waits for it. */
	async start(): Promise<void> {
		invariant(this.#observation == null, "this workspace viewer is already running");
		let observation: RoomsManagedObservation | null = null;
		try {
			// Local cancellation needs the exact request. A remote registration
			// can be reclaimed after disconnect. Never repeat a refused write.
			observation = await this.#port.over((link) =>
				registerObservation(
					link.workspace,
					this.local ? (request) => this.#observationRequest = request : undefined,
				)
			);
			this.#observation = observation;
			const registered = observation;
			const first = await this.#port.over(() => confirmWorkspace(registered, this.#clock, this.#receiver.signal));
			this.#received(first);
			this.#observing = this.#observe(first.cursor, registered, this.#port.current());
		} catch (error) {
			if (!this.linkTells(error)) throw error;
			// No loop observes what this registered, and the new link holds its own.
			if (observation != null) {
				if (this.#observation === observation) this.#observation = null;
				observation.free();
			}
		}
		this.#activity.start();
		await this.effects.restore();
	}
	async #observe(cursor: Uint8Array, observation: RoomsManagedObservation, stamp: Stamp): Promise<void> {
		let refresh: Uint8Array | null = null;
		try {
			while (!this.#stopped && this.#port.isCurrent(stamp)) {
				const retry = this.#retryObservation;
				try {
					if (refresh == null) {
						const update: ObservationView = await this.#port.overStamped(
							stamp,
							() => observation.receive(cursor),
						)
							.finally(this.link?.quiet());
						if (this.#stopped || !this.#port.isCurrent(stamp)) break;
						if (!permitted(update.source, "observeWorkspace")) {
							cursor = update.cursor;
							this.#received({ ...update, snapshot: null, checkedAt: this.#clock.now() });
							continue;
						}
						this.#view.invalidate();
						this.#changes.changed();
						refresh = update.cursor;
					}
					const withdrawal = this.#view.withdrawal;
					const start = refresh;
					const next: ConfirmedWorkspace = await this.#port.overStamped(
						stamp,
						() =>
							confirmWorkspace(
								observation,
								this.#clock,
								this.#receiver.signal,
								start,
							),
					);
					if (this.#stopped || !this.#port.isCurrent(stamp)) break;
					if (withdrawal !== this.#view.withdrawal && next.snapshot != null) continue;
					this.#received(next);
					cursor = next.cursor;
					refresh = null;
				} catch (error) {
					// A replaced link's failures belong to the link, not to its successor.
					if (this.#stopped || !this.#port.isCurrent(stamp)) break;
					this.#observationFailed(error);
					// Retry must also recover a failed receive on a quiet workspace.
					refresh ??= cursor;
					while (
						!this.#stopped && this.#port.isCurrent(stamp) && retry === this.#retryObservation
					) await this.#changes.wait(this.#changes.count);
				}
			}
		} finally {
			// The registration of a replaced link retires with its session.
			if (observation !== this.#observation) observation.free();
		}
	}
	/** A call failed, and the port charged a lost connection under it to its
	 * link. That loss is the link's to tell, in its one notice. Any other
	 * failure is reported under `source`, and the caller shows it: returns
	 * which. */
	#failed(source: string, error: unknown): boolean {
		if (this.linkTells(error)) return false;
		this.#report(source, error);
		return true;
	}
	/** The observation failed in its own loop. The failure stands until the
	 * next answer or a retry. */
	#observationFailed(error: unknown): void {
		if (this.#failed(text.observation, error)) this.#observationFailure = error;
		this.#retryingUpdates = false;
		this.#changes.changed();
	}
	/** Forwards `SessionLink.onRelink`. */
	onRelink(listener: () => void): () => void {
		return this.#link.onRelink(listener);
	}
	/** Put the new link's handles in place and make it live, in one turn. Its
	 * snapshot is admitted first, the one step that can refuse it, so a refusal
	 * leaves every old handle in place. */
	#install({ workspace, observation, first }: DialedLink, live: () => void): void {
		this.#received(first, () => {
			const stale = this.#workspace;
			this.#workspace = workspace;
			this.#observation = observation;
			this.#receiver.abort();
			this.#receiver = new AbortController();
			live();
			this.#activity.relink();
			// Pending calls own their handles and remain stamped with the old link.
			stale.free();
			if (this.#observing != null) void this.#replaced.track(this.#observing);
			this.#observing = this.#observe(first.cursor, observation, this.#port.current());
		});
	}
	command(...args: Parameters<ManagedEffects["command"]>): Promise<ManagedOperation> {
		return this.effects.command(...args);
	}
	execute<T>(
		operation: string,
		prepare: () => Promise<ManagedOperation>,
		then: (command: ManagedOperation, after: Committed) => Promise<T>,
	): Promise<T> {
		return this.effects.execute<T>(operation, prepare, then);
	}
	/** Send one change and finish what follows its commit, over the next link
	 * when a loss ends it. `prepare` makes the first send, and `then` runs once
	 * the change committed, and again over each new link a loss ends it on. */
	press<T>(
		operation: string,
		prepare: (sending: Sending) => Promise<ManagedOperation>,
		then: (command: ManagedOperation, after: Committed) => Promise<T>,
		signal?: AbortSignal,
	): Promise<T> {
		return this.effects.execute<T>(
			operation,
			() => prepare({ command: (...a) => this.command(...a), perform: (...a) => this.perform(...a) }),
			then,
			signal,
		);
	}
	/** Give up on one open change for good, and say how it ended: a held
	 * acquisition is freed here, which releases it, and a receipt is released
	 * at the workspace, which answers `kept` when its result was adopted. */
	releaseOperation(id: string): Promise<ReleaseEnd> {
		return this.actions.pending.includes(id)
			? this.actions.release(id).then(() => "released")
			: this.effects.releaseOperation(id);
	}
	completeOperation(id: string): Promise<void> {
		return this.effects.completeOperation(id);
	}
	completeResult(operation: ManagedOperation): Promise<unknown> {
		return this.effects.completeResult(operation);
	}
	perform(...args: Parameters<ManagedEffects["perform"]>): Promise<ManagedOperation> {
		return this.effects.perform(...args);
	}
	finish(operation: ManagedOperation): void {
		this.effects.finish(operation);
	}
	resume(id: string): Promise<ManagedOperation> {
		return this.effects.resume(id);
	}
	selectWorkspace(uri: string | null): Promise<void> {
		return this.selection.select(uri);
	}
	close(): Promise<void> {
		return this.#closing ??= this.#close().catch((error) => {
			this.#closing = null;
			throw error;
		});
	}
	async #close(): Promise<void> {
		this.#receiver.abort();
		this.#view.close();
		// The link stops first, so no dial starts while the page closes. Closing
		// the application below ends a dial in flight, which the link waits for.
		const linked = this.link?.live ?? true;
		const linkClosed = this.link?.close();
		this.management.stop();
		this.actions.stop();
		this.reads.stop();
		this.drafts.stop();
		this.navigation.stop();
		this.openings.stop();
		this.typing.stop();
		this.following.stop();
		this.selection.stop();
		this.#changes.changed();
		// Keep the observation handle if cancellation refuses. A retry uses the
		// original registration and cannot create a second watcher.
		if (this.#observationRequest != null) {
			this.#observation = await this.#observationRequest.submit();
			this.#observationRequest.free();
			this.#observationRequest = null;
		}
		if (this.link == null) await this.#observation?.cancel();
		else if (linked) {
			await this.#observation?.cancel().catch(() => {
				// best-effort: a registration the session is not told to cancel
				// retires with the session's link, which closes below.
			});
		}
		await this.#presentation?.();
		this.#presentation = null;
		await this.application.close();
		await linkClosed;
		await this.actions.close();
		await this.reads.close();
		await this.drafts.close();
		await this.navigation.close();
		await this.openings.close();
		await this.typing.close();
		await Promise.allSettled([
			this.#inFlight.settled(),
			this.#observing,
			this.#activity.running,
			this.#replaced.settled(),
		]);
		this.#observation?.free();
		this.#observation = null;
		this.#activity.free();
		await this.effects.close();
		await this.management.close();
		this.selection.close();
		this.#workspace.free();
		this.#custody.free();
		this.application.free();
		this.#changes.clear();
		this.#link.clear();
	}
}
