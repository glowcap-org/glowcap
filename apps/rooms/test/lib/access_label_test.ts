// An access label is counted in UTF-8 bytes, the unit the session process
// refuses it in (`access_label_fits` in rooms-application): the page asks one
// rule where it issues an access and where it renames one.
import { MAX_ACCESS_LABEL_BYTES } from "../../lib/generated/application_data.ts";
import { accessLabelFits } from "../../lib/limits.ts";
import { accessLabelSaid } from "../../lib/text/access.ts";
import { assert } from "../support/assert.ts";

Deno.test("a label at the byte limit fits and one byte over does not", () => {
	assert(accessLabelFits("a".repeat(MAX_ACCESS_LABEL_BYTES)), "a label at the limit was refused");
	assert(!accessLabelFits("a".repeat(MAX_ACCESS_LABEL_BYTES + 1)), "a label one byte over was taken");
});

Deno.test("a label is counted in bytes, not UTF-16 units", () => {
	const euros = MAX_ACCESS_LABEL_BYTES / 3;
	assert(accessLabelFits("€".repeat(euros)), "forty euro signs fill the limit exactly");
	assert(!accessLabelFits("€".repeat(euros + 1)), "forty-one euro signs are 123 bytes though 41 units");
});

Deno.test("a label that does not fit says so, and one with a lone surrogate does not fit", () => {
	assert(accessLabelSaid("a".repeat(MAX_ACCESS_LABEL_BYTES)) === "", "a label at the limit was refused");
	assert(
		accessLabelSaid("a".repeat(MAX_ACCESS_LABEL_BYTES + 1)) === "That label is too long.",
		"an over-long label said nothing",
	);
	assert(!accessLabelFits("ab\ud800"), "a lone surrogate fit");
	assert(
		accessLabelSaid("ab\ud800") === "That label has text Rooms can’t save.",
		"a lone surrogate was not told it is malformed",
	);
});
