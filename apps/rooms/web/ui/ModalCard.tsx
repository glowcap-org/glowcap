// The surface used by modal cards and forms. A content-sized card grows around
// its own scroll body. Live records own their sizing and scroll behavior.

import { type ComponentPropsWithRef, useImperativeHandle, useRef } from "react";
import { classNames } from "./classes.ts";
import { useModalHeight } from "./modal_height.ts";

type SurfaceSizing = {
	/** The surface already sizes its own content viewport. */
	fixedHeight?: boolean;
};

const CARD = "modal-card card-plane";

export function ModalCard(
	{ className, fixedHeight = false, ref, ...card }: ComponentPropsWithRef<"div"> & SurfaceSizing,
) {
	const shell = useRef<HTMLDivElement>(null);
	useImperativeHandle(ref, () => shell.current!, []);
	useModalHeight(shell, !fixedHeight);
	return (
		<div
			{...card}
			ref={shell}
			data-fit-height={fixedHeight ? undefined : ""}
			className={classNames(CARD, className)}
		/>
	);
}

export function ModalForm(
	{ className, fixedHeight = false, ref, ...form }: ComponentPropsWithRef<"form"> & SurfaceSizing,
) {
	const shell = useRef<HTMLFormElement>(null);
	useImperativeHandle(ref, () => shell.current!, []);
	useModalHeight(shell, !fixedHeight);
	return (
		<form
			{...form}
			ref={shell}
			data-fit-height={fixedHeight ? undefined : ""}
			className={classNames(CARD, className)}
		/>
	);
}
