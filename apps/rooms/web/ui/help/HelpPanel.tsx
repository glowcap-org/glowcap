// What each tab of Help says. Loads when Help opens, so a visit that never
// asks for it does not carry the text.

import { Fragment } from "react";
import { keyLabel } from "../chat/composer/keys.ts";
import type { HelpTab } from "../state/store.ts";
import {
	helpAbout,
	helpAboutCredit,
	helpAboutLead,
	helpBuild,
	helpCapability,
	helpCapabilitySaid,
	helpCopyBuild,
	helpDirectory,
	helpDirectorySaid,
	helpGlossaryLead,
	helpLink,
	helpLinkSaid,
	helpLocator,
	helpLocatorSaid,
	helpSession,
	helpSessionSaid,
	helpSturdyref,
	helpSturdyrefSaid,
	helpSwiss,
	helpSwissAfter,
	helpSwissBefore,
	helpSwissSecret,
	type LinkedText,
} from "../../../lib/text/help_panels.ts";
import {
	writingExamples,
	writingLead,
	writingMore,
	writingSeeColumn,
	writingShortcuts,
	writingShortcutsTitle,
	writingTypeColumn,
} from "../../../lib/text/writing_help.ts";
import { CopyField } from "../controls/Copy.tsx";
import { RichText } from "../message/RichText.tsx";

/** A catalog sentence with links in it. Every link leaves the page, so each
 * opens beside it rather than over the room. */
function Linked({ parts }: { parts: LinkedText }) {
	return parts.map((part, at) =>
		typeof part === "string"
			? <Fragment key={at}>{part}</Fragment>
			: <a key={at} href={part.href} target="_blank" rel="noreferrer">{part.text}</a>
	);
}

/** One tab's text. `onSecret` opens the parts catalog. */
export function HelpPanel({ tab, onSecret }: { tab: HelpTab; onSecret: () => void }) {
	switch (tab) {
		case "about":
			return (
				<>
					<p className="help-lead">
						<Linked parts={helpAboutLead} />
					</p>
					<dl className="glossary">
						{helpAbout.map((fact) => (
							<div key={fact.title}>
								<dt>{fact.title}</dt>
								<dd>{fact.said}</dd>
							</div>
						))}
						<div>
							<dt>{helpBuild}</dt>
							<dd>
								<CopyField
									text={document.documentElement.dataset.uiBuild ?? null}
									label={helpCopyBuild}
								/>
							</dd>
						</div>
					</dl>
					<p className="hint guidance">
						<Linked parts={helpAboutCredit} />
					</p>
				</>
			);
		case "writing":
			return (
				<>
					<p className="hint guidance">
						<Linked parts={writingLead} />
					</p>
					{
						/* A table read across one row: the source on the left, and on
								    the right what the parser a message goes through makes of it,
								    drawn as a message. The help shows the grammar rather than
								    describing it, so it cannot drift from what a message actually
								    becomes. Each example is its own row group under its name. */
					}
					<table className="help-writing">
						<thead>
							<tr>
								<th scope="col">{writingTypeColumn}</th>
								<th scope="col">{writingSeeColumn}</th>
							</tr>
						</thead>
						{writingExamples.map((example) => (
							<tbody key={example.what}>
								<tr>
									<th scope="rowgroup" colSpan={2}>{example.what}</th>
								</tr>
								<tr>
									<td className="help-source">
										<pre><code>{example.source}</code></pre>
									</td>
									<td className="bubble help-example">
										<RichText text={example.source} nick="" />
									</td>
								</tr>
							</tbody>
						))}
					</table>
					<p className="hint guidance">
						<Linked parts={writingMore} />
					</p>
					<h4 className="overline help-keys-title">{writingShortcutsTitle}</h4>
					<ul className="help-keys">
						{writingShortcuts.map((shortcut) => (
							<li key={shortcut.what}>
								<span>
									{shortcut.keys.map((key, at) => (
										<Fragment key={key}>
											{at > 0 && " "}
											<kbd>{keyLabel(key)}</kbd>
										</Fragment>
									))}
								</span>
								<span>{shortcut.what}</span>
							</li>
						))}
					</ul>
				</>
			);
		case "glossary":
			return (
				<>
					<p className="hint guidance">{helpGlossaryLead}</p>
					<dl className="glossary">
						<div>
							<dt>{helpDirectory}</dt>
							<dd>{helpDirectorySaid}</dd>
						</div>
						<div>
							<dt>{helpSession}</dt>
							<dd>{helpSessionSaid}</dd>
						</div>
						<div>
							<dt>{helpLocator}</dt>
							<dd>{helpLocatorSaid}</dd>
						</div>
						<div>
							<dt>{helpLink}</dt>
							<dd>{helpLinkSaid}</dd>
						</div>
						<div>
							<dt>{helpCapability}</dt>
							<dd>{helpCapabilitySaid}</dd>
						</div>
						<div>
							<dt>{helpSwiss}</dt>
							<dd>
								{helpSwissBefore}{" "}
								<button
									id="glossarySecret"
									type="button"
									className="secret-door"
									onClick={onSecret}
								>
									{helpSwissSecret}
								</button>
								{helpSwissAfter}
							</dd>
						</div>
						<div>
							<dt>{helpSturdyref}</dt>
							<dd>{helpSturdyrefSaid}</dd>
						</div>
					</dl>
				</>
			);
	}
}
