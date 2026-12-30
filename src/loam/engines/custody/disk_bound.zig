//! Whether a disk engine holds its store to its disk in place of the size
//! it was given. A store's file can grow by the room its disk has left, so
//! a size larger than the file plus that room is one the disk cannot hold.

/// One engine's standing against its disk.
pub const DiskBound = struct {
    /// The store's limits are the disk's, not the size it was given.
    bound: bool = false,

    /// The size to hold the store to before a write, or null to leave its
    /// limits as they are. `given` is the size the engine was opened or
    /// resized with, `file_bytes` the bytes of it the disk already holds, and `room`
    /// the bytes the disk can still take, in whole units of `unit`. A disk
    /// with room for the given size gives that size back once.
    pub fn capacity(self: *DiskBound, given: usize, file_bytes: usize, room: usize, unit: usize) ?usize {
        const disk = file_bytes +| (room - room % unit);
        if (disk < given) {
            self.bound = true;
            return disk;
        }
        if (!self.bound) return null;
        self.bound = false;
        return given;
    }
};
