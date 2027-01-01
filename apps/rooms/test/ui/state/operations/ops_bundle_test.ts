// Capability bundles keep one canonical editable draft and never silently discard labelled values.
import "../../../support/browser_application.ts";
import { formatOpsBundle, opsBundleReady, parseOpsBundleDraft } from "../../../../web/ui/state/operations/bundle.ts";
import { failureView } from "../../../../lib/text/failure.ts";
import { LOCAL_REFUSALS } from "../../../../lib/text/local_refusals.ts";
import { assertEquals } from "../../../support/assert.ts";

Deno.test("the capability bundle controls and text edit one canonical draft", () => {
	const text =
		"ROOMS-DIAGNOSTICS ocapn://127.0.0.1%3A1234.tcp/s/diagnostics-swiss\nROOMS-OPERATOR ocapn://127.0.0.1%3A1234.tcp/s/operator-swiss";
	const draft = parseOpsBundleDraft(text);
	assertEquals(formatOpsBundle(draft), text);
	assertEquals(opsBundleReady(draft), true);
	const incomplete = parseOpsBundleDraft("ROOMS-OPERATOR");
	assertEquals(incomplete.has("operator"), true);
	assertEquals(incomplete.get("operator"), "");
	assertEquals(opsBundleReady(incomplete), false);
	const unfinished = new Map([["operator" as const, "value with spaces"]]);
	let said = "";
	try {
		formatOpsBundle(unfinished);
	} catch (error) {
		said = error instanceof Error ? error.message : String(error);
	}
	assertEquals(said, "Enter the complete capability URI printed by the server.");
	assertEquals(opsBundleReady(unfinished), false);
});

Deno.test("the editable capability bundle canonicalizes grammar whitespace without changing values", () => {
	const draft = parseOpsBundleDraft(
		"\n  ROOMS-DIAGNOSTICS   ocapn://127.0.0.1%3A1234.tcp/s/diagnostics-swiss  \n\tROOMS-OPERATOR\tocapn://127.0.0.1%3A1234.tcp/s/operator-swiss\t\n",
	);
	assertEquals(
		formatOpsBundle(draft),
		"ROOMS-DIAGNOSTICS ocapn://127.0.0.1%3A1234.tcp/s/diagnostics-swiss\nROOMS-OPERATOR ocapn://127.0.0.1%3A1234.tcp/s/operator-swiss",
	);
});

Deno.test("the editable capability bundle refuses text it would have to drop", () => {
	for (const raw of ["rooms: ready", "ROOMS-OPERATOR one extra", "ROOMS-OPERATOR one\nROOMS-OPERATOR two"]) {
		let refused = false;
		try {
			parseOpsBundleDraft(raw);
		} catch (error) {
			assertEquals(failureView(error).code, "local-capability-set-unreadable");
			assertEquals(failureView(error).retry, "after-request-change");
			refused = true;
		}
		assertEquals(refused, true);
	}
});

Deno.test("an oversized paste is told its own reason, never to copy more", () => {
	let view = null;
	try {
		parseOpsBundleDraft(`ROOMS-OPERATOR ${"x".repeat(1 << 20)}`);
	} catch (error) {
		view = failureView(error);
	}
	assertEquals(view?.summary, LOCAL_REFUSALS["capability-set-unreadable"].summary);
	assertEquals(view?.detail, "The capability set exceeds its text limit.");
});
