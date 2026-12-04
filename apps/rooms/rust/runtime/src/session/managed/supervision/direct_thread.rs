//! One watch URI per live direct worker. Its route coordinate is the
//! generation under which the peer's reciprocal capability was checked.
use rooms_application::content::session::custody::{DirectAccess, FieldKey};

type Route = FieldKey<DirectAccess>;

#[derive(Default)]
pub(super) struct Publication(Option<(Route, String)>);

impl Publication {
	pub fn read(&self, route: Route) -> Option<&str> {
		self.0
			.as_ref()
			.filter(|(held, _)| route == *held)
			.map(|(_, link)| link.as_str())
	}

	/// URI text is bounded at wire admission. Only a changed announcement
	/// allocates, and its old allocation is released with the worker or update.
	pub fn set(&mut self, route: Route, link: &str, present: bool) {
		let holds = self.read(route) == Some(link);
		match (present, holds) {
			(true, false) => self.0 = Some((route, link.to_owned())),
			(false, true) => self.0 = None,
			_ => {}
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use std::num::NonZeroU64;

	#[test]
	fn a_replacement_route_requires_its_own_publication() {
		let old = FieldKey::new(NonZeroU64::MIN, NonZeroU64::MIN);
		let fresh = FieldKey::new(NonZeroU64::MIN, NonZeroU64::new(2).unwrap());
		let link = "ocapn://peer.iroh/s/watch";
		let mut publication = Publication::default();
		publication.set(old, link, true);
		assert_eq!(publication.read(old), Some(link));
		assert_eq!(publication.read(fresh), None);
		publication.set(fresh, link, true);
		assert_eq!(publication.read(old), None);
		assert_eq!(publication.read(fresh), Some(link));
		publication.set(old, link, false);
		publication.set(fresh, "ocapn://peer.iroh/s/older-watch", false);
		assert_eq!(publication.read(fresh), Some(link));
		publication.set(fresh, link, false);
		assert_eq!(publication.read(fresh), None);
	}
}
