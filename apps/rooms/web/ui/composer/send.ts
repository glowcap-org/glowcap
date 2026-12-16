// One interpretation of a new composer submission for every Rooms controller.
// The result retains asynchronous command completion. Admission is not success.

import { invariant } from "../../../lib/invariant.ts";
import * as z from "zod/mini";
import { applicationModule } from "../application.ts";
import type { CommandPowers } from "../commands.ts";
import { applyCommandPlan, type Effect, EffectSchema } from "../commands/execute.ts";
import { type Conv, conversationTakesFiles } from "../conversation.ts";
import type { DraftPreview } from "../link_preview.ts";

export interface ComposerDraft {
	readonly text: string;
	readonly files: readonly File[];
	readonly keeping?: readonly unknown[];
	readonly changing?: number;
	readonly previews: readonly DraftPreview[];
}

export type PreparedComposerSend =
	| { kind: "nothing" }
	| { kind: "handled"; original: string; retires?: "conversation" | "directory"; completion?: Promise<void> }
	| { kind: "refused"; why: string }
	| { kind: "send"; original: string; text: string; files: readonly File[]; previewUrls: readonly string[] };

export function composerLineRefusal(conv: Conv, text: string): string | null {
	return applicationModule().composerLineRefusal(text, conv.type === "room" ? conv.lineBytes : undefined) ?? null;
}

export type ComposerPlan =
	| { kind: "nothing" }
	| { kind: "refused"; why: string }
	| Extract<PreparedComposerSend, { kind: "send" }>
	| { kind: "command"; plan: Effect; original: string };

type Prepared =
	| { kind: "nothing" }
	| { kind: "refused"; why: string }
	| { kind: "send"; text: string }
	| { kind: "command"; plan: Effect };

/** The plan grammar is Rust's. An answer outside it is a defect in the shared
 * build, never a sendable shape. */
const PreparedSchema: z.ZodMiniType<Prepared> = z.discriminatedUnion("kind", [
	z.object({ kind: z.literal("nothing") }),
	z.object({ kind: z.literal("refused"), why: z.string() }),
	z.object({ kind: z.literal("send"), text: z.string() }),
	z.object({ kind: z.literal("command"), plan: EffectSchema }),
]);

export function prepareComposerSend(
	conv: Conv | null,
	draft: ComposerDraft,
	powers: CommandPowers,
): PreparedComposerSend {
	return applyComposerPlan(planComposerSend(conv, draft, powers), conv, powers);
}

/** How a draft goes when it is not read for a command. */
export interface ComposerWriting {
	/** The draft is a line to an agent in its session, which goes as written,
	 * since the agent reads a leading slash as its own command. */
	readonly toAgent?: boolean;
	/** The draft holds words given back to the message box, unchanged since,
	 * which go again exactly as they first went: as written text. */
	readonly written?: boolean;
}

/** Interpret without executing. A queued gesture owns this bounded plan. */
export function planComposerSend(
	conv: Conv | null,
	draft: ComposerDraft,
	powers: CommandPowers,
	{ toAgent = false, written = false }: ComposerWriting = {},
): ComposerPlan {
	const original = draft.text;
	const files = [...draft.files];
	const audience = conv?.type === "room" ? conv.audience : undefined;
	const wanted = audience?.length ? new Set(audience.map((name) => name.toLowerCase())) : undefined;
	const recipients = wanted && conv
		? {
			audience,
			availableAudience: powers.roster(conv.key).filter((member) =>
				member.online && wanted.has(member.name.toLowerCase())
			).map((member) => member.name),
		}
		: {};
	const raw: unknown = JSON.parse(
		applicationModule().prepareComposer(JSON.stringify({
			text: original,
			...recipients,
			place: conv?.type === "dm" ? "direct" : conv?.type ?? "none",
			you: powers.you(),
			away: powers.standingHere() !== "",
			lineLimit: conv?.type === "room" ? conv.lineBytes ?? null : null,
			canPostFiles: conversationTakesFiles(conv),
			files: files.map((file) => ({
				name: file.name,
				mime: file.type || "application/octet-stream",
				size: file.size,
			})),
			keeping: draft.keeping != null,
			editing: draft.changing != null,
			toAgent,
			written,
		})),
	);
	const proven = z.safeParse(PreparedSchema, raw);
	if (!proven.success) {
		invariant(false, `the Rooms application answered an invalid composer plan:\n${z.prettifyError(proven.error)}`);
	}
	const prepared = proven.data;
	if (prepared.kind === "nothing" || prepared.kind === "refused") return prepared;
	if (prepared.kind === "command") {
		return { ...prepared, original };
	}
	return {
		kind: "send",
		original,
		text: prepared.text,
		files,
		previewUrls: draft.previews.filter((preview) => preview.state !== "removed").map((preview) => preview.url),
	};
}

export function applyComposerPlan(plan: ComposerPlan, conv: Conv | null, powers: CommandPowers): PreparedComposerSend {
	if (plan.kind !== "command") return plan;
	const outcome = applyCommandPlan(plan.plan, powers, conv);
	if (outcome.kind === "refused") return outcome;
	invariant(outcome.kind === "done", "a command effect unexpectedly produced a message");
	return { kind: "handled", original: plan.original, retires: outcome.retires, completion: outcome.completion };
}
