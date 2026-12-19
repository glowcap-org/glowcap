//! The workspace can retire a view while its provider session lives on.
use super::{Disposition, Origin, Shown};
use crate::bot::rooms::PublicationRoutes;

#[cfg(all(test, feature = "test-support"))]
mod tests;

pub(super) fn inspect(shown: &Shown, routes: &PublicationRoutes) -> bool {
	let departed = |origin: &Origin, admitted| {
		routes.departed(
			admitted,
			&origin.conversation,
			origin.kind,
			origin.direct_scope.as_ref(),
		)
	};
	let mut shared = shown.shared.borrow_mut();
	let reattached = shared.inspected(routes);
	shared.retire_departed(departed);
	let mut held = shown.held.borrow_mut();
	for one in held.extract_if(.., |one| {
		shared.host_has_ended(one.handle) || departed(&one.route.origin, one.admitted)
	}) {
		shown.retire(one, Disposition::CloseAndWithdraw);
	}
	reattached
}
