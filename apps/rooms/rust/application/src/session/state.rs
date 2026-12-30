//! Operation identity and safe-integer revisions. Durability lives in the managed runtime.
pub use crate::fields::{SafeInteger, Text};

pub type OperationId = Text<128, true>;
/// An identifier the workspace mints for its own rows.
pub type RowId = Text<65536, true>;
