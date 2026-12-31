// What the operator has asked of a deployment, and how it stands.

export type Approval = { request: string; node: string };

export type Pending = Approval & {
	withdrawing?: boolean;
	notice?: string;
	/** The notice says that nothing answered, which a later report can. */
	unanswered?: true;
};
/** How a review or a request for `node` ended. One with no `kind` is neither
 * the operator's success nor a refusal, such as a withdrawal that was taken. */
export type Ended = { node: string; said: string; kind?: "success" | "warning" | "failure" };
export type Interaction = null | Ended | { review: Approval } | Pending;
