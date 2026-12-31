import type { Page } from "playwright";
import { composerReadDraft, composerStopReadingDraft } from "../../lib/text/controls.ts";
import { fail } from "../support/fail.ts";

interface SpeechProbe {
	spoken: { text: string; local: boolean; preferred: boolean }[];
	cancelled: number;
	voicesReady(): void;
	finish(index: number): void;
}

export async function installDraftSpeech(tab: Page): Promise<void> {
	await tab.addInitScript(() => {
		class Utterance {
			voice?: { localService: boolean; lang: string };
			onend?: () => void;
			constructor(readonly text: string) {}
		}
		let ready = false;
		const utterances: Utterance[] = [];
		const record: SpeechProbe = {
			spoken: [],
			cancelled: 0,
			voicesReady() {
				ready = true;
				synth.dispatchEvent(new Event("voiceschanged"));
			},
			finish(index) {
				utterances[index].onend?.();
			},
		};
		const synth = Object.assign(new EventTarget(), {
			getVoices: () =>
				ready
					? [
						{ lang: navigator.language, localService: false, default: true },
						{ lang: "en-GB", localService: true, default: true },
						{ lang: navigator.language, localService: true, default: false },
					]
					: [],
			speak: (utterance: Utterance) => {
				utterances.push(utterance);
				record.spoken.push({
					text: utterance.text,
					local: utterance.voice?.localService === true,
					preferred: utterance.voice?.lang === navigator.language,
				});
			},
			cancel: () => record.cancelled++,
		});
		Object.defineProperties(window, {
			speechSynthesis: { value: synth },
			SpeechSynthesisUtterance: { value: Utterance },
			draftSpeechProbe: { value: record },
		});
	});
}

export async function proveDraftSpeech(tab: Page): Promise<void> {
	const field = tab.locator("#line");
	const read = tab.getByRole("button", { name: composerReadDraft });
	const stop = tab.getByRole("button", { name: composerStopReadingDraft });
	const draft = "This draft stays in the composer.";
	const probe = () =>
		tab.evaluate(() => {
			const { spoken, cancelled } = Reflect.get(window, "draftSpeechProbe") as SpeechProbe;
			return { spoken, cancelled };
		});

	await field.fill(draft);
	if (await read.count() !== 0) fail("draft playback was offered before voices arrived");
	await tab.evaluate(() => (Reflect.get(window, "draftSpeechProbe") as SpeechProbe).voicesReady());
	const composingKept = await field.evaluate((element) =>
		element.dispatchEvent(
			new KeyboardEvent("keydown", {
				key: "b",
				ctrlKey: !/mac|iphone|ipad|ipod/i.test(navigator.platform),
				metaKey: /mac|iphone|ipad|ipod/i.test(navigator.platform),
				isComposing: true,
				bubbles: true,
				cancelable: true,
			}),
		)
	);
	if (!composingKept) fail("the formatting shortcut took a key from native composition");
	await read.click();
	await stop.waitFor();
	const first = await probe();
	if (
		first.spoken.length !== 1 || first.spoken[0].text !== draft || !first.spoken[0].local ||
		!first.spoken[0].preferred
	) {
		fail("draft playback did not give the draft to the device voice");
	}
	await stop.click();
	await read.waitFor();
	if ((await probe()).cancelled !== 1 || await field.inputValue() !== draft) {
		fail("stopping playback did not preserve the editable draft");
	}
	await read.click();
	await tab.evaluate(() => (Reflect.get(window, "draftSpeechProbe") as SpeechProbe).finish(0));
	if (!(await stop.isVisible())) fail("a completed old utterance stopped the current draft");
	await field.fill("");
	await stop.waitFor({ state: "detached" });
	if ((await probe()).cancelled !== 2) fail("clearing the draft left its speech playing");

	await field.fill(draft);
	await read.click();
	await stop.waitFor();
	await tab.click("#settingsBtn");
	await tab.locator("#settingsTitle").waitFor();
	if ((await probe()).cancelled !== 3) fail("a modal left the draft playing behind it");
	await tab.keyboard.press("Escape");
	await read.waitFor();
	await field.fill("");
}
