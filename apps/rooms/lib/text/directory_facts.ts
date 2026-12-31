// What a card says of a directory, on its own card, on a room's and on a
// person's. It loads with the first of them.

export const directoryNameNotGranted = "Not granted yet";
export const directoryNoNameYet = "Not yet: no name granted here";
export const directoryReachable = "Others can reach you here";
export function directoryRoomsCount(rooms: number): string {
	return rooms === 1 ? "1 room" : `${rooms} rooms`;
}
export const directoryRoomsNone = "None";
export const directoryRoomsYouAreIn = "Rooms you’re in";
