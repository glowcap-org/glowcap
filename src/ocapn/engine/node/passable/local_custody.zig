//! Custody of the local references a staged payload names, from its staging
//! until the Session records them.
//! The change on acquire and the one on release each walk the owned tree
//! (`Custody.updateIn`), and neither walks a recipient session where no row
//! takes custody. The staging admission already certified the depth.
//!
//! The acquire could loop over the admission's inventory, but the release runs
//! after that inventory is freed. One walk shared by both makes them visit the
//! same occurrences by construction, and a batch waiting for its gift ids
//! keeps no slot list for its release.
//!
//! The rows a session holds may change between the two. A row that took
//! custody keeps the walk active until its hold is returned, and a row minted
//! after `stamp` is passed over, so a release never returns a hold the acquire
//! did not take.
const session = @import("session");
const passable = @import("../passable.zig");
const Custody = session.Session.LocalCustody;

/// Apply `change` to every local reference the payload names. A retryable
/// refusal retains again on the restored original tree, whose holds it had
/// returned.
pub fn update(owner: *session.Session, payload: *const passable.Outbound, stamp: u64, comptime change: Custody.Change) void {
    switch (payload.*) {
        .message => |*message| switch (message.*) {
            .deliver => |*deliver| {
                if (deliver.resolve_me_desc) |reference| if (reference.exportPosition()) |position| {
                    _ = Custody.update(owner, position, stamp, change);
                };
                Custody.updateIn(owner, deliver.args, stamp, change);
            },
            else => {},
        },
        .answer_settlement => |*settlement| switch (settlement.resolution) {
            .fulfill => |*value| Custody.updateIn(owner, value[0..1], stamp, change),
            .@"break" => {},
        },
    }
}
