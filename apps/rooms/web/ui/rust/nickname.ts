import { applicationModule } from "./application.ts";

/** Why no room will grant `nick`, in the application's words, or null. */
export function nickRefusal(nick: string): string | null {
	return applicationModule().nicknameRefusal(nick) ?? null;
}
