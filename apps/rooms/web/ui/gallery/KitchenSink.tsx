// Every rooms control, in one place. Reached from Help's title: a pointer
// double-clicks it, a keyboard Tabs to it and presses Enter.
//
// Not a product surface: nothing here is how a reader does a job. It exists so
// a change to a button, a tone, or a notice can be seen next to its siblings
// without hunting through Settings, the rail, and the log.

import { useState } from "react";
import { MAX_SHARING_DEPTH } from "../../../lib/generated/application_data.ts";
import { accessText, sharingWords } from "../../../lib/text/access.ts";
import { Allowance, answerAllowing } from "../controls/Allowance.tsx";
import { Avatar, PresenceAvatar } from "../controls/Avatar.tsx";
import { JOIN_ADDRESS_SHAPE, JOIN_DEFAULT_ROOM } from "../state/joining/joining.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { Field } from "../controls/Field.tsx";
import { WorkingAction } from "../controls/WorkingAction.tsx";
import { avatarLabel } from "../../../lib/text/controls.ts";
import { joinAccessLabel, joinChooseDirectory } from "../../../lib/text/join.ts";
import { JoinField, JoinPrefix } from "../cards/JoinField.tsx";
import { CopyButton, CopyField } from "../controls/Copy.tsx";
import { Icon, type IconName, paths } from "../controls/icons.tsx";
import { IconButton, type IconButtonTone } from "../controls/IconButton.tsx";
import { Said } from "../controls/Said.tsx";
import { Switch } from "../controls/Switch.tsx";
import { PHASE_SAID } from "../content/text.ts";
import { KitchenAnswers } from "./KitchenAnswers.tsx";
import { KitchenLive } from "./KitchenLive.tsx";
import { Row, Sample } from "./KitchenSample.tsx";
import { Checkbox } from "../controls/Checkbox.tsx";
import { Input } from "../controls/Input.tsx";
import { Select } from "../controls/Select.tsx";

/** Each is the token of its name. */
const swatches = ["ink", "ink-soft", "paper", "paper-raised", "accent", "teal", "irc", "danger", "warn", "rule"];
const typeRamp = ["display", "title", "body", "ui", "caption", "tiny"];

/** Every glyph, in definition order, including both readings of the mark. */
const iconNames = [...Object.keys(paths), "mark", "mark-line"] as IconName[];
const iconTones: readonly IconButtonTone[] = [
	"neutral",
	"accent",
	"teal",
	"danger",
];

/** A directory's name and how it is doing, either of them left out. */
const DIRECTORIES = [
	["this directory", ""],
	["127.0.0.1:6000", PHASE_SAID.reconnecting],
	["", PHASE_SAID.disconnected],
] as const;

export function KitchenSink() {
	const [on, setOn] = useState(true);
	const [kept, setKept] = useState(true);
	const [sharing, setSharing] = useState(() => answerAllowing(4));
	return (
		<div id="kitchenSink" className="kitchen">
			<p className="lead guidance">The parts this window is made of.</p>
			<Sample label="Color">
				<Row>
					{swatches.map((name) => (
						<span key={name} className="kitchen-swatch">
							<span className="kitchen-chip" style={{ background: `var(--${name})` }} />
							{name}
						</span>
					))}
				</Row>
			</Sample>
			<Sample label="Type">
				<Row>
					{typeRamp.map((name) => (
						<span key={name} className="kitchen-type" style={{ fontSize: `var(--type-${name})` }}>
							{name}
						</span>
					))}
				</Row>
			</Sample>
			<Sample label="Icons">
				<Row>
					{iconNames.map((name) => (
						<span key={name} className="kitchen-icon" title={name}>
							<Icon name={name} size={18} />
						</span>
					))}
				</Row>
			</Sample>
			<Sample label="Icon buttons">
				<Row>
					<IconButton icon="gear" label="Outline" />
					<IconButton icon="gear" label="Ghost" variant="ghost" />
					<IconButton icon="gear" label="Solid" variant="solid" tone="accent" />
					<IconButton icon="gear" label="Small" size="small" />
					<IconButton icon="gear" label="Large" size="large" />
					<IconButton icon="gear" label="Circle" shape="circle" />
					<IconButton icon="bell" label="With a count" badge={3} />
					<IconButton icon="gear" label="Disabled" disabled />
					<IconButton icon="gear" label="Pressed" aria-pressed="true" />
					<IconButton id="kitchenBusyIcon" icon="gear" label="Working" busy />
				</Row>
				<Row plate="dark">
					<IconButton icon="close" label="inverse ghost" variant="ghost" tone="inverse" />
					<IconButton icon="expand" label="inverse solid" variant="solid" tone="inverse" size="small" />
				</Row>
				<Row plate="accent">
					<IconButton icon="close" label="on-accent ghost" variant="ghost" tone="on-accent" size="small" />
					<IconButton icon="retry" label="on-accent retry" variant="ghost" tone="on-accent" size="small" />
				</Row>
				<Row>
					{iconTones.map((tone) => <IconButton key={tone} icon="gear" label={tone} tone={tone} />)}
				</Row>
			</Sample>
			<Sample
				label="Buttons"
				note="The commitment is amber, one that takes something away is red, and the quiet way out is teal. Small is the height of the small icon button, normal the in-row height, large the field height. A wait says what it is doing, and the × beside it stops it."
			>
				<Row>
					<Button>Save</Button>
					<Button variant="danger">Delete</Button>
					<Button variant="quiet">Close</Button>
					<Button id="kitchenBusyButton" busy>Saving</Button>
					<Button disabled>Disabled</Button>
				</Row>
				<Row>
					<Button size="large">Join room</Button>
					<Button size="large" variant="danger">Leave</Button>
					<Button size="large" variant="quiet">Stay</Button>
				</Row>
				<div className="kitchen-stack">
					<WorkingAction size="large" block busy stopLabel="Stop joining" onStop={() => undefined}>
						Joining…
					</WorkingAction>
				</div>
				<p className="kitchen-prose">
					Use <Button variant="link">this directory</Button> or{" "}
					<Button variant="link">a step sideways</Button>.
				</p>
			</Sample>
			<Sample
				label="A question"
				note="What you must act on stands over the box, and what only informs sits under it. An act beside a field stands level with it, and under it on a phone. Inline lays a short list on one name column."
			>
				<div className="kitchen-stack">
					<Field id="kitchenFieldPlain" label="Display name" hint="Shown beside what you say.">
						{(wiring) => (
							<Input
								id={wiring.id}
								readOnly
								value="alice"
								aria-describedby={wiring.describedBy}
							/>
						)}
					</Field>
					<div className="field-row">
						<Field
							id="kitchenFieldRow"
							label="Session link"
							said="Paste the session's ocapn:// link."
						>
							{(wiring) => (
								<Input
									id={wiring.id}
									readOnly
									value="not a link"
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
								/>
							)}
						</Field>
						<Button size="large">Attach</Button>
					</div>
					<Field id="kitchenFieldSelect" label="Access">
						{(wiring) => (
							<Select id={wiring.id} defaultValue="interact">
								<option value="observe">Read only</option>
								<option value="interact">Can interact</option>
							</Select>
						)}
					</Field>
					<Field id="kitchenFieldInline" label="port" layout="inline">
						{(wiring) => (
							<Input
								id={wiring.id}
								readOnly
								placeholder="an ephemeral port"
							/>
						)}
					</Field>
				</div>
			</Sample>
			<Sample
				label="Acts"
				note="At the end of the line they belong to, the commitment last. A card's own foot fills the width instead."
			>
				<div className="kitchen-stack">
					<div className="actions">
						<Button variant="quiet">Discard</Button>
						<Button>Save changes</Button>
					</div>
					<Said kind="success">Links saved.</Said>
					<div className="actions" data-fill>
						<Button size="large" variant="quiet">Stay</Button>
						<Button size="large">Join room</Button>
					</div>
				</div>
			</Sample>
			<Sample
				label="A second step"
				note="What will be lost, in the reader's words, then the way out and the commitment. The rule at the left is the commitment's tone."
			>
				<div className="kitchen-stack">
					<Confirm
						focusOnMount={false}
						label="Leave the room"
						say="Leave #design? You can come back by its name."
						keep="Stay"
						commit="Leave"
						onKeep={() => undefined}
						onCommit={() => undefined}
					/>
					<Confirm
						focusOnMount={false}
						label="Continue locally"
						tone="primary"
						say="This browser detaches and keeps working from a local copy. Later changes will not sync."
						keep="Stay attached"
						commit="Continue locally"
						onKeep={() => undefined}
						onCommit={() => undefined}
					/>
				</div>
			</Sample>
			<Sample
				label="Entries"
				note="One thing the surface knows about per row: the name, a short fact, the acts at the line's end, and the longer facts under it."
			>
				<div className="kitchen-stack">
					<ul className="entries">
						<li className="entry">
							<div className="entry-head">
								<span className="entry-name">clear-keyed-relay</span>
								<span className="tag">this page</span>
								<div className="actions">
									<Button variant="quiet">Revoke…</Button>
								</div>
							</div>
							<p className="entry-meta">
								from ocapn://example
							</p>
						</li>
						<li className="entry" data-idle="true">
							<div className="entry-head">
								<span className="entry-name">onion</span>
								<span className="entry-meta">unavailable</span>
							</div>
							<p className="hint">This server was started without a running Tor.</p>
						</li>
					</ul>
					<p className="empty">Nothing here yet.</p>
				</div>
			</Sample>
			<Sample
				label="Chips"
				note="A short fact beside a name. Teal is the default. A list whose chips are a scale rather than a set of equals ranks them with a tone."
			>
				<Row>
					<span className="tag">this page</span>
					<span className="tag" data-tone="quiet">Read only</span>
					<span className="tag">Can interact</span>
					<span className="tag" data-tone="warn">Can administer</span>
				</Row>
			</Sample>
			<Sample label="A door" note="A mark, a name and one sentence, and the act that goes through it.">
				<div className="kitchen-stack">
					<div className="launch">
						<span className="launch-mark" aria-hidden="true">
							<Icon name="session" size={18} />
						</span>
						<div className="launch-copy">
							<p className="launch-title">
								<span>Local session</span>
								<span className="tag">This browser</span>
							</p>
							<p className="hint">This browser owns this session.</p>
						</div>
						<Button variant="quiet">Manage local data…</Button>
					</div>
				</div>
			</Sample>
			<Sample label="Switch">
				<Row>
					<div className="switch-row">
						<p className="group-label" id="kitchenSwitch">A labeled on/off</p>
						<Switch
							checked={on}
							label="A labeled on/off"
							aria-labelledby="kitchenSwitch"
							onClick={() => setOn((was) => !was)}
						/>
					</div>
				</Row>
			</Sample>
			<Sample
				label="Checkbox"
				note="A choice inside a form that still has its own submit."
			>
				<Row>
					<label className="check-row">
						<Checkbox checked={kept} onChange={(event) => setKept(event.target.checked)} />
						<span>Remember on this device</span>
					</label>
				</Row>
			</Sample>
			<Sample
				label="An allowance"
				note="None and unlimited are answers of their own, so no number stands for either."
			>
				<div className="kitchen-stack">
					<Allowance
						id="kitchenAllowance"
						label={accessText.depth}
						words={sharingWords}
						answer={sharing}
						max={MAX_SHARING_DEPTH}
						onChange={setSharing}
					/>
				</div>
			</Sample>
			<Sample label="Copy">
				<Row>
					<CopyButton text="ocapn://example" label="Copy the sample locator" />
				</Row>
				<CopyField id="kitchenLocator" text="ocapn://example" label="Copy the sample locator" />
				<CopyField
					text="ocapn://127.0.0.1%3A9765.tcp/s/cGFuY2FrZS1kZXNpZ24tc3lzdGVtLWNvbXBhY3QtY29weQ"
					label="Copy the sample locator, compactly"
				/>
				<CopyField
					compact={false}
					text="ocapn://127.0.0.1%3A9765.tcp/s/cGFuY2FrZS1kZXNpZ24tc3lzdGVtLWNvbXBhY3QtZXhwYW5kZWQtY29weQ"
					label="Copy the expanded sample locator"
				/>
			</Sample>
			<Sample label="Person">
				<Row>
					<Avatar name="Alice" />
					<Avatar name="Bob" />
					<span className="kitchen-person">
						<Avatar name="Alice" />
						Alice
					</span>
				</Row>
			</Sample>
			<Sample
				label="Person, present"
				note="The chip wearing its presence: filled when online, hollow when offline, away by weight. The ring borrows the surface behind it."
			>
				<Row>
					<PresenceAvatar name="Alice" state="online" />
					<PresenceAvatar name="Bob" state="away" reason="lunch" />
					<PresenceAvatar name="Carol" state="offline" />
				</Row>
			</Sample>
			<Sample
				label="Join field"
				note="A prefix that looks like a preview and is the control: the directory mark opens held locators, the hash becomes a lock when the room is private, and your picture stands by your name."
			>
				<div className="kitchen-stack" data-dir="home">
					<JoinField>
						<JoinPrefix className="join-prefix-dir" label={joinChooseDirectory}>
							<Icon name="directory" size={18} />
						</JoinPrefix>
						<input readOnly placeholder={JOIN_ADDRESS_SHAPE} />
					</JoinField>
					<JoinField>
						<JoinPrefix label={joinAccessLabel("open", "moderated")}>
							<span className="join-hash" aria-hidden="true">#</span>
						</JoinPrefix>
						<input readOnly placeholder={JOIN_DEFAULT_ROOM} />
					</JoinField>
					<JoinField>
						<JoinPrefix label={avatarLabel}>
							<Avatar name="Alice" />
						</JoinPrefix>
						<input readOnly value="Alice" />
					</JoinField>
				</div>
			</Sample>
			<Sample
				label="A room's directory"
				note="Which directory the room is on, and how it is doing once it has been out of reach for two seconds. Pressing it opens the directory."
			>
				<div className="kitchen-stage">
					{DIRECTORIES.map(([name, standing]) => (
						<Button key={name + standing} variant="caption" className="rwhere">
							<Icon name="directory" size={12} />
							{name !== "" && <span className="rwhere-said">in {name}</span>}
							{standing !== "" && <span className="rwhere-how">{standing}</span>}
						</Button>
					))}
				</div>
			</Sample>
			<KitchenAnswers />
			<KitchenLive />
		</div>
	);
}
