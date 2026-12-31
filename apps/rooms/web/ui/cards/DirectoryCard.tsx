// What is known about one directory this tab holds, on its own surface.
//
// Every conversation names the directory it is on, and pressing those words
// opens that directory. This card still answers the three questions a locator
// raises and a name cannot, from the directory conversation's title: the same
// pattern a room's title uses. That title's close mark leaves the directory
// rather than putting the view away, and asks here when that loses something.
// Settings // keeps this page's locators and opens that same conversation for the directory
// that served the page.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import { memo, Suspense, useRef } from "react";
import { useShallow } from "zustand/react/shallow";
import { dirMarkIn, type DirView } from "../state/rooms/directory.ts";
import { useRoomsState } from "../state/use_state.ts";
import { useAppActs } from "../state/app_acts.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { directoryCardPart } from "../../../lib/text/conversation.ts";
import { useLast, useModalDialog } from "../behavior/modal.ts";
import { useLayer } from "../behavior/use_layer.ts";
import { ModalHead } from "../controls/ModalHead.tsx";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";
import { Icon } from "../controls/icons.tsx";
import { Surface } from "../behavior/async_action.ts";
import { ModalCard } from "../controls/ModalCard.tsx";
import { useCloseForm } from "../behavior/commitment.tsx";
import { DIRECTORY_STANDING } from "../behavior/change_groups.ts";

/** The directory card's body, which loads inside its open dialog. */
const loadDirectoryBody = kept(() => import("./DirectoryBody.tsx"));

/** Stays mounted through the close transition so the card can leave the way
 * it arrived. The open/closed decision still belongs out here: the dialog
 * hook keys on that boolean, not on its own mount. */
export const DirectoryCard = memo(function DirectoryCard() {
	const { layer, open, held, onExited } = useLayer("directory");
	const dirs = useRoomsState((state) => state.dirs);
	const standing = useRoomsState((state) => state.standing);
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dir = layer == null ? null : dirs.get(layer.dir) ?? null;
	const occupancy = useRoomsState(
		useShallow((state) => {
			if (dir == null) return { rooms: 0, lines: 0 };
			let rooms = 0;
			let lines = 0;
			for (const conv of state.convs.values()) {
				if (conv.dir !== dir.id) continue;
				if (conv.type === "room") rooms++;
				else if (conv.type === "dm") lines++;
			}
			return { rooms, lines };
		}),
	);
	// The whole painted answer shares the card's held lifetime. Retaining only
	// the directory while occupancy has already zeroed rewrites the card as
	// it leaves, so the reverse transition would show facts that were never true.
	const shown = useLast(
		dir === null ? null : {
			dir,
			rooms: occupancy.rooms,
			lines: occupancy.lines,
			mark: dirMarkIn(dir.id, homeDirectory, dirs),
			standing,
			homeDirectory,
		},
	);
	if (!held || shown === null) return null;
	return (
		<Surface shown={open}>
			<DirectoryDialog
				open={open}
				onExited={onExited}
				{...shown}
				askingLeave={layer?.leaving === true}
			/>
		</Surface>
	);
});

const DirectoryBody = arriving(loadDirectoryBody, (module) => module.DirectoryBody);

function DirectoryDialog(
	{ open, onExited, dir, rooms, lines, mark, standing, homeDirectory, askingLeave }: {
		open: boolean;
		onExited: () => void;
		dir: DirView;
		rooms: number;
		lines: number;
		mark: string | undefined;
		standing: string;
		homeDirectory: DirId | null;
		askingLeave: boolean;
	},
) {
	const app = useAppActs();
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	// The hook owns the whole modal lifecycle (showing, Escape, the backdrop
	// press, and where focus lands) so this component never opens a dialog by
	// hand and never has a second way to close one.
	const requestClose = useCloseForm(DIRECTORY_STANDING, () => app.closeLayer("directory"));
	useModalDialog(dialog, requestClose, close, open, onExited);
	const name = directoryName(dir.id, homeDirectory);
	return (
		// `modal` is the layer; its ::backdrop uses the same `--cover` paint as
		// the phone's `#cover`. `modal-card` is the panel that rises in it. Naming
		// its own shapes instead got this dialog none of that, and it opened as
		// the browser's own grey box in the middle of the screen.
		<dialog ref={dialog} className="modal" aria-labelledby="dircardTitle">
			{
				/* The card wears the directory's own mark, the same one its rows carry
				    in the rail: this card is what is known about that directory, and
				    arriving here from a coloured line to find nothing coloured makes a
				    reader check they opened the right one. Only when the rail is
				    marking at all, so the card never asserts a distinction nothing
				    else on screen is drawing. */
			}
			<ModalCard className="dircard" data-dir={mark}>
				<div className="modal-body">
					<ModalHead
						titleId="dircardTitle"
						mark={
							<span className="dircard-mark" aria-hidden="true">
								<Icon name="directory" size={14} />
							</span>
						}
						title={name}
						closeId="dircardClose"
						closeRef={close}
						onClose={requestClose}
					/>

					<ErrorBoundary part={directoryCardPart}>
						<Suspense fallback={<LoadingSurface what={directoryCardPart} layout="pane" />}>
							<DirectoryBody
								dir={dir}
								name={name}
								rooms={rooms}
								lines={lines}
								standing={standing}
								open={open}
								askingLeave={askingLeave}
							/>
						</Suspense>
					</ErrorBoundary>
				</div>
			</ModalCard>
		</dialog>
	);
}
