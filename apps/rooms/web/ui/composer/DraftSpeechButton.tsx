import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { composerReadDraft, composerReadDraftFailed, composerStopReadingDraft } from "../../../lib/text/controls.ts";
import { IconButton } from "../IconButton.tsx";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { useTopModalLayer } from "../modal.ts";
import { toast } from "../store.ts";

type StopSpeech = (update?: boolean) => void;

// Main and agent composers can be mounted together. Only the utterance
// that owns playback may cancel the page's speech queue.
let activeSpeech: StopSpeech | undefined;

function localVoice(speech: SpeechSynthesis, language: string): SpeechSynthesisVoice | undefined {
	const voices = speech.getVoices().filter((voice) => voice.localService);
	const base = language.toLowerCase().split("-")[0];
	return voices.find((voice) => voice.lang.toLowerCase() === language.toLowerCase()) ??
		voices.find((voice) => voice.lang.toLowerCase().split("-")[0] === base) ??
		voices.find((voice) => voice.default) ??
		voices[0];
}

export function DraftSpeechButton({ text, mobile }: { text: string; mobile: boolean }) {
	const projection = useRoomsProjection();
	const [voice, setVoice] = useState<SpeechSynthesisVoice>();
	const [reading, setReading] = useState(false);
	const own = useRef<StopSpeech>(undefined);
	const modal = useTopModalLayer();
	const covered = useRoomsState((state) => mobile && (state.listScreen || state.rosterSheet));
	const blank = text.trim() === "";

	useEffect(() => {
		const speech = globalThis.speechSynthesis;
		if (speech == null || typeof SpeechSynthesisUtterance !== "function") return;
		const language = document.documentElement.lang || navigator.language;
		const findVoice = () => setVoice(localVoice(speech, language));
		findVoice();
		speech.addEventListener("voiceschanged", findVoice);
		return () => speech.removeEventListener("voiceschanged", findVoice);
	}, []);
	useLayoutEffect(() => () => own.current?.(false), []);
	// Do not keep reading a private draft when Stop becomes inaccessible.
	useLayoutEffect(() => {
		own.current?.();
	}, [modal, covered]);
	useEffect(() => {
		if (!reading) return;
		const hide = () => {
			if (document.hidden) own.current?.();
		};
		document.addEventListener("visibilitychange", hide);
		return () => document.removeEventListener("visibilitychange", hide);
	}, [reading]);
	useLayoutEffect(() => {
		if (blank) own.current?.();
	}, [blank]);

	if (blank || (!voice && !reading)) return null;
	const toggle = () => {
		if (own.current != null) {
			own.current();
			return;
		}
		if (!voice) return;
		activeSpeech?.();
		const speech = globalThis.speechSynthesis;
		const finish = (error: boolean, update: boolean) => {
			if (activeSpeech !== stop) return false;
			activeSpeech = undefined;
			own.current = undefined;
			if (update) {
				setReading(false);
				if (error) toast(projection, "warning", composerReadDraftFailed);
			}
			return true;
		};
		const stop: StopSpeech = (update = true) => {
			if (finish(false, update)) speech.cancel();
		};
		own.current = activeSpeech = stop;
		setReading(true);
		try {
			const utterance = new SpeechSynthesisUtterance(text);
			utterance.voice = voice;
			utterance.lang = voice.lang;
			utterance.onend = () => finish(false, true);
			utterance.onerror = (event) => finish(event.error !== "canceled" && event.error !== "interrupted", true);
			speech.speak(utterance);
		} catch {
			finish(true, true);
		}
	};

	return (
		<IconButton
			data-arrival="rise"
			icon={reading ? "stop" : "speaker"}
			label={reading ? composerStopReadingDraft : composerReadDraft}
			size={mobile ? "large" : "normal"}
			variant="ghost"
			tone={reading ? "teal" : "neutral"}
			onMouseDown={(event) => event.preventDefault()}
			onClick={toggle}
		/>
	);
}
