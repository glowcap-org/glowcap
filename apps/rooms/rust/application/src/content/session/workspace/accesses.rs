//! Saved management rows: a held use, a held control, or both, and where an
//! issue of the row's access stands in its managed owner's inventory.
use super::{FieldKey, Id, custody};
use serde::{Deserialize, Serialize};

/// Independent held use and control. This row selects saved occurrences only.
/// Labels, permissions, and status belong to Loam's managed owner.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Access {
	pub id: Id,
	pub access: Option<FieldKey<custody::SessionAccess>>,
	pub control: Option<FieldKey<custody::SessionControl>>,
	/// Where this session's issue of the row's access stands.
	#[serde(default, skip_serializing_if = "Option::is_none")]
	pub issue: Option<Issue>,
}

/// An issue reserves its row at a place before it derives an access, and
/// saves the access's inventory entry with its control.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase", deny_unknown_fields)]
pub enum Issue {
	/// The control is not saved yet. Issuing again at this place with the
	/// same request returns that same access.
	Unsaved(Place),
	/// The entry the saved control manages, so the row still names its access
	/// once a revoke has ended the control.
	Saved(Entry),
}

/// One access in a managed owner's inventory.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
	pub slot: u32,
	pub generation: u64,
}

/// A managed owner's derivation sequence and revision for one issue.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Place {
	pub sequence: u32,
	pub revision: u64,
}
