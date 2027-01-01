// The durable room and manager links one room client holds.

import type { Ref, Session } from "@glowcap/runtime";
import { ask } from "../ask.ts";
import { LINK } from "../../protocol.ts";
import type { RoomAuthorityKind } from "../../room/policy.ts";
import { parseRoomsSturdyref } from "../locator.ts";
import { RoomManager } from "./manager.ts";

const swissDecoder = new TextDecoder("utf-8", { fatal: true });

/** A pushed authority retirement. `token` identifies the exact sturdyref
 * generation that ended, so a delayed notice cannot erase a later grant. */
export interface RoomAuthorityChange {
	readonly kind: RoomAuthorityKind;
	readonly token: string;
}

/** The opaque durable-publication identity carried by a Rooms sturdyref.
 * Applications compare it for lifecycle synchronization. Transport, codec,
 * and CapTP profile selection remain owned below this layer. */
function roomAuthorityToken(sturdyref: string): string {
	const token = swissDecoder.decode(parseRoomsSturdyref(sturdyref).swissnum);
	if (token === "") throw new Error("a room authority sturdyref has no publication identity");
	return token;
}

/** The durable authority one room membership has accumulated: the room
 * sturdyref and the manager sturdyref, with the tokens that name them. */
export class RoomLinks {
	readonly #session: Session;
	readonly #room: Ref;
	#roomLink: string | null = null;
	#managerLink: string | null = null;
	#roomToken: string | null = null;
	#managerToken: string | null = null;

	constructor(session: Session, room: Ref) {
		this.#session = session;
		this.#room = room;
	}

	/** Create or recover the room's durable sturdyref. */
	async link(): Promise<string> {
		const authority = this.#managerLink == null
			? await this.#roomAuthority()
			: await this.#roomAuthorityFromManager(this.#managerLink);
		this.#roomLink = authority.link;
		this.#roomToken = authority.token;
		return authority.link;
	}

	async #roomAuthorityFromManager(managerLink: string): Promise<{ token: string; link: string }> {
		const manager = await RoomManager.take(this.#session, this.#room, managerLink);
		const link = await manager.roomLink();
		return { token: roomAuthorityToken(link), link };
	}

	async #roomAuthority(): Promise<{ token: string; link: string }> {
		const link = await ask(this.#session, this.#room, LINK, [], "the room did not answer linking itself");
		if (typeof link !== "string" || link.length === 0) {
			throw new Error("link() did not return a sturdyref");
		}
		return { token: roomAuthorityToken(link), link };
	}

	async takeManager(managerLink: string): Promise<void> {
		await RoomManager.take(this.#session, this.#room, managerLink);
		this.#managerLink = managerLink;
		this.#managerToken = roomAuthorityToken(managerLink);
	}

	get roomLink(): string | null {
		return this.#roomLink;
	}

	get managerLink(): string | null {
		return this.#managerLink;
	}

	/** Forget authority the server explicitly rotated. */
	forget(change: RoomAuthorityChange): void {
		if (change.kind === "room" && this.#roomToken === change.token) {
			this.#roomLink = null;
			this.#roomToken = null;
		}
		if (change.kind === "manager" && this.#managerToken === change.token) {
			this.#managerLink = null;
			this.#managerToken = null;
		}
	}
}
