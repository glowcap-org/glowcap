import { classNames } from "./classes.ts";
import { busyPress, ControlProgress, useProgress } from "./presentation.ts";
// The one rooms control whose meaning is carried by an interface icon.
//
// Callers choose three independent facts: size is touch/layout geometry,
// variant is how much surface the control draws, and tone is its semantic or
// contextual colour. The component owns everything easy to drift, reset,
// icon size, shape, tooltip, accessible name, focus, hover, pressed, and
// disabled treatment. Buttons that carry their meaning in words are the
// separate family next door in `Button.tsx`, and content-as-controls (a room
// row, a message act) are neither.

import type { ComponentPropsWithRef, ReactNode } from "react";
import { Icon, type IconName } from "./icons.tsx";

type IconButtonSize = "small" | "normal" | "large";
type IconButtonVariant = "ghost" | "outline" | "solid";
export type IconButtonTone = "neutral" | "accent" | "teal" | "danger" | "inverse" | "on-accent";
type IconButtonShape = "rounded" | "circle";

export type IconButtonProps =
	& Omit<ComponentPropsWithRef<"button">, "aria-label" | "children">
	& {
		icon: IconName;
		label: string;
		size?: IconButtonSize;
		/** Glyph size inside the control. Leave this off to take the size
		 * step. Pass it only when a glyph has to disagree with that step. */
		iconSize?: number;
		variant?: IconButtonVariant;
		tone?: IconButtonTone;
		shape?: IconButtonShape;
		/** A short count attached to the icon: the figure, or the element that
		 * draws it. Never arbitrary button content. */
		badge?: ReactNode;
		/** The action is in flight. The control keeps the keyboard and refuses
		 * a second press (`busyPress`), and the glyph gives way to the shared
		 * progress ring once it shows. */
		busy?: boolean;
	};

const iconSizes: Record<IconButtonSize, number> = {
	small: 15,
	normal: 18,
	large: 20,
};

export function IconButton({
	icon,
	label,
	size = "normal",
	iconSize,
	variant = "outline",
	tone = "neutral",
	shape = "rounded",
	badge,
	busy = false,
	className,
	title,
	type = "button",
	disabled,
	onClick,
	...button
}: IconButtonProps) {
	const classes = classNames("icon-button", className);
	const progress = useProgress(busy);
	return (
		<>
			<button
				{...button}
				{...busyPress(busy, disabled, onClick)}
				type={type}
				className={classes}
				data-size={size}
				data-variant={variant}
				data-tone={tone}
				data-shape={shape}
				data-busy={progress || undefined}
				aria-label={label}
				title={title ?? label}
			>
				<Icon name={icon} size={iconSize ?? iconSizes[size]} />
				{badge !== undefined && <span className="icon-button-badge" aria-hidden="true">{badge}</span>}
			</button>
			<ControlProgress active={progress} label={label} />
		</>
	);
}
