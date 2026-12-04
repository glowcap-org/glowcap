use super::*;

/// A direct peer reads the watch through its reciprocal inbox. Reuse the
/// watch if publication needs another attempt after its route becomes ready.
pub(in crate::bot::engine) async fn publish_direct<R: Rooms>(env: &Env<'_, R>, handle: Handle) {
	let pending = env.shown_threads.held.borrow().iter().find_map(|one| {
		if one.handle != handle || one.direct_published {
			return None;
		}
		Some((one.origin.direct_scope.clone()?, one.direct_watch.clone()))
	});
	let Some((scope, watch)) = pending else { return };
	let watch = match watch {
		Some(watch) => watch,
		None => {
			let share = super::super::feed::shown(env.config);
			let Ok(shared) = within(HOSTING_DEADLINE, env.rooms.share::<Thread>(handle, &share, None)).await else {
				return;
			};
			let watch = shared.link;
			let mut held = env.shown_threads.held.borrow_mut();
			let Some(one) = held.iter_mut().find(|one| one.handle == handle) else {
				return;
			};
			one.direct_watch = Some(watch.clone());
			watch
		}
	};
	if within(
		HOSTING_DEADLINE,
		env.rooms.publish_direct_thread(handle, &scope, &watch, true),
	)
	.await
	.is_ok()
	{
		let mut held = env.shown_threads.held.borrow_mut();
		if let Some(one) = held
			.iter_mut()
			.find(|one| one.handle == handle && one.origin.direct_scope.as_ref() == Some(&scope))
		{
			one.direct_published = true;
			env.minted.record(watch.link(), &one.origin.conversation);
		}
	}
}

/// Withdraw this watch through the same route that admitted its publication.
pub(super) async fn withdraw_direct<R: Rooms>(env: &Env<'_, R>, one: &One) {
	if let (Some(scope), Some(watch)) = (&one.origin.direct_scope, &one.direct_watch)
		&& let Err(error) = within(
			HOSTING_DEADLINE,
			env.rooms.publish_direct_thread(one.handle, scope, watch, false),
		)
		.await
	{
		env.store.log(&format!(
			"the direct session watch could not be withdrawn: {}",
			error.message
		));
	}
}
