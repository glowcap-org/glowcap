import { deployment as copy } from "../../../../lib/text/deployment.ts";
import type { Approval, Report } from "./report.ts";

type Pending = Approval & { withdrawing?: boolean };
export type Interaction = string | { review: Approval } | Pending;
export const reportLifetime = 90_000;
export function fresh(report: Report, now: number) {
	return Math.abs(now - report.updated) < reportLifetime;
}

/** A review belongs to a single uninterrupted offer. A submitted request
 * survives a disconnect until the controller reports its outcome. */
export function advance(current: Interaction, report: Report | null | undefined, stale: boolean): Interaction {
	if (typeof current === "string") return current;
	if ("review" in current) {
		const { request, node } = current.review;
		return !stale && report?.revision === request && report.offers[node] ? current : copy.expired;
	}
	if (report === undefined) return current;
	return report === null ? copy.unconfirmed : receipt(current, report) ?? current;
}

export function receipt(pending: Pending, report: Report) {
	const matches = (item: Approval) => item.request === pending.request && item.node === pending.node;
	const ack = report.receipts?.find(matches);
	if (ack) return ack.verified ? copy.verified : ack.reason || copy.unconfirmed;
	if (report.revision === pending.request || (report.active && matches(report.active))) return;
	return copy.unconfirmed;
}
