import { deployment as copy } from "../../../../lib/text/deployment.ts";
import type { DeploymentFailure } from "../../controller/session.ts";
import type { Approval, Report } from "./report.ts";

type Pending = Approval & {
	withdrawing?: boolean;
	notice?: string;
	/** The notice says that nothing answered, which a later report can. */
	unanswered?: true;
};
/** How a review or a request for `node` ended. One with no `kind` is neither
 * the operator's success nor a refusal, such as a withdrawal that was taken. */
type Ended = { node: string; said: string; kind?: "success" | "warning" | "failure" };
export type Interaction = null | Ended | { review: Approval } | Pending;
/** What a page drawn again keeps: a request the host has still to answer. A
 * review, and an outcome already said, went with the page before it. */
export function resumed(held: Interaction): Interaction {
	return held != null && "request" in held ? held : null;
}
export const reportLifetime = 90_000;
/** How long to wait before the next read. One held long enough to go out of
 * date is read again first, so a report that came on time is never called
 * late for having been read too early. */
export function nextRead(every: number, report: Report | null | undefined, now: number): number {
	const left = report ? report.updated + reportLifetime - now : 0;
	return left > 0 ? Math.min(every, Math.max(3_000, left - 5_000)) : every;
}
export function fresh(report: Report, now: number) {
	return Math.abs(now - report.updated) < reportLifetime;
}

/** Why a review closed by itself: the report stopped, or a newer check
 * replaced what it showed. */
export function reviewClosed(node: string, stale: boolean): Ended {
	return { node, said: stale ? copy.interrupted : copy.expired, kind: "warning" };
}

/** A review belongs to a single uninterrupted offer. A submitted request
 * survives a disconnect until the controller reports its outcome. */
export function advance(current: Interaction, report: Report | null | undefined, stale: boolean): Interaction {
	if (current == null || "said" in current) return current;
	if ("review" in current) {
		const { request, node } = current.review;
		return !stale && report?.revision === request && report.offers[node] ? current : reviewClosed(node, stale);
	}
	if (report === undefined) return current;
	if (report === null) return unconfirmed(current.node);
	const ended = receipt(current, report);
	if (ended != null) return ended;
	// An approval the report lists as active was heard after all.
	return current.unanswered && !current.withdrawing && !stale && report.active != null
		? { request: current.request, node: current.node }
		: current;
}

/** What a failed request leaves. The controller's report travels on its own, so
 * one that may have arrived is still waited for. A withdrawal the host refused
 * leaves the approval it was for, which the page goes on watching. A receipt or
 * a withdrawal can land first, and then the failure changes nothing. */
export function failed(current: Interaction, sent: Pending, failure: DeploymentFailure): Interaction {
	if (current !== sent) return current;
	if (failure.unanswered) return { ...sent, notice: failure.why, unanswered: true };
	return sent.withdrawing
		? { request: sent.request, node: sent.node, notice: failure.why }
		: { node: sent.node, said: failure.why, kind: "failure" };
}

function unconfirmed(node: string): Ended {
	return { node, said: copy.unconfirmed, kind: "warning" };
}

export function receipt(pending: Pending, report: Report): Ended | undefined {
	const { node } = pending;
	const matches = (item: Approval) => item.request === pending.request && item.node === pending.node;
	const ack = report.receipts?.find(matches);
	if (ack?.verified) {
		return pending.withdrawing
			? { node, said: copy.alreadyFinished }
			: { node, said: copy.verified, kind: "success" };
	}
	if (ack?.reason) {
		return pending.withdrawing && ack.withdrawn
			? { node, said: ack.reason }
			: { node, said: ack.reason, kind: "failure" };
	}
	if (ack) return unconfirmed(node);
	if (report.revision === pending.request || (report.active && matches(report.active))) return;
	return unconfirmed(node);
}

/** Where an answer is said: the key of the change or group it is about, or ""
 * for the page's head. The head says a success, because its change is done and
 * one listed there since is another. It also says how an earlier request ended
 * while a repair runs, because that repair can be someone else's. */
export function placeOf(
	at: Interaction,
	active: Approval | null | undefined,
	groups: readonly { key: string; changes: readonly { key: string }[] }[],
): string {
	if (at == null || "review" in at || ("said" in at && (at.kind === "success" || active))) return "";
	const { node } = at;
	const shown = active
		? active.node === node
		: groups.some(({ key, changes }) =>
			key === node ? changes.length > 1 : changes.some((one) => one.key === node)
		);
	return shown ? node : "";
}
