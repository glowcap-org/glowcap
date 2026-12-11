import { type ReactNode, useLayoutEffect, useRef } from "react";

function resize(wrapper: HTMLElement, before: number, after: number, remaining?: number): Animation {
	const style = getComputedStyle(wrapper);
	const time = style.getPropertyValue("--ocv-motion-travel").trim();
	return wrapper.animate(
		[
			{ height: `${before}px`, overflow: "clip" },
			{ height: `${after}px`, overflow: "clip" },
		],
		{
			duration: remaining ?? parseFloat(time) * (time.endsWith("ms") ? 1 : 1000),
			easing: style.getPropertyValue("--ocv-ease-travel").trim(),
		},
	);
}

/** Keep the divider attached to Details as a selection changes its height.
 * The observed section always has its natural size. The wrapper can pick up
 * from its current height if another selection or a reflow interrupts it. */
export function InspectorDetailsSurface({ selection, children }: { selection: string; children: ReactNode }) {
	const surface = useRef<HTMLDivElement>(null);
	const naturalHeight = useRef<number | null>(null);
	const motion = useRef<Animation | null>(null);

	useLayoutEffect(() => {
		const wrapper = surface.current;
		const section = wrapper?.firstElementChild;
		if (wrapper == null || section == null) return;

		const observer = new ResizeObserver(([entry]) => {
			const after = entry?.borderBoxSize[0]?.blockSize ?? section.getBoundingClientRect().height;
			const previous = naturalHeight.current;
			naturalHeight.current = after;
			const active = motion.current;
			if (active?.playState !== "running" || Math.abs(after - (previous ?? after)) < 1) return;
			const before = wrapper.getBoundingClientRect().height;
			const remaining = Number(active.effect?.getTiming().duration) - Number(active.currentTime);
			active.cancel();
			motion.current = remaining > 0 ? resize(wrapper, before, after, remaining) : null;
		});
		observer.observe(section, { box: "border-box" });
		return () => {
			observer.disconnect();
			motion.current?.cancel();
		};
	}, []);

	useLayoutEffect(() => {
		const wrapper = surface.current;
		const section = wrapper?.firstElementChild;
		if (wrapper == null || section == null) return;
		const before = motion.current?.playState === "running"
			? wrapper.getBoundingClientRect().height
			: naturalHeight.current;
		motion.current?.cancel();
		motion.current = null;
		const after = section.getBoundingClientRect().height;
		naturalHeight.current = after;
		if (
			before === null || Math.abs(after - before) < 1 ||
			document.hidden || matchMedia("(prefers-reduced-motion: reduce)").matches
		) return;

		motion.current = resize(wrapper, before, after);
	}, [selection]);

	return <div className="ocv-inspector-details" ref={surface}>{children}</div>;
}
