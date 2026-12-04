//! Explicit device deletion can remove obsolete schemas. The request retains
//! its callbacks and local erasure effects even when its observer goes away.
use super::Error;
use glowcap::loam::{BrowserStorageFence, BrowserStoreLock};
use std::{
	cell::{Cell, RefCell},
	rc::Rc,
};
use tokio::sync::Notify;
use wasm_bindgen::{JsCast, closure::Closure};
use web_sys::{Event, IdbFactory, IdbOpenDbRequest};

type Callback = Closure<dyn FnMut(Event)>;
pub(super) struct Deletion {
	request: IdbOpenDbRequest,
	finished: Cell<bool>,
	blocked: Cell<bool>,
	outcome: RefCell<Option<Result<(), Error>>>,
	changed: Notify,
	claim: RefCell<Option<BrowserStoreLock>>,
	profile: RefCell<Option<Rc<BrowserStorageFence>>>,
	callbacks: RefCell<Vec<Callback>>,
	retained: RefCell<Option<Rc<Self>>>,
}
impl Deletion {
	pub(super) fn start_named(
		name: &str,
		claim: Option<BrowserStoreLock>,
		profile: Option<Rc<BrowserStorageFence>>,
	) -> Result<Rc<Self>, Error> {
		let factory = js_sys::Reflect::get(&js_sys::global(), &"indexedDB".into())?
			.dyn_into::<IdbFactory>()
			.map_err(|_| Error::Unavailable)?;
		let request = factory.delete_database(name)?;
		let state = Rc::new(Self {
			request,
			finished: Cell::new(false),
			blocked: Cell::new(false),
			outcome: RefCell::default(),
			changed: Notify::new(),
			claim: RefCell::new(claim),
			profile: RefCell::new(profile),
			callbacks: RefCell::default(),
			retained: RefCell::default(),
		});
		let weak = Rc::downgrade(&state);
		let success = Closure::wrap(Box::new(move |_: Event| {
			if let Some(state) = weak.upgrade() {
				state.finish(Ok(()));
			}
		}) as Box<dyn FnMut(Event)>);
		let weak = Rc::downgrade(&state);
		let error = Closure::wrap(Box::new(move |_: Event| {
			if let Some(state) = weak.upgrade() {
				let error = state
					.request
					.error()
					.ok()
					.flatten()
					.map(|error| Error::from(wasm_bindgen::JsValue::from(error)))
					.unwrap_or(Error::Unavailable);
				state.finish(Err(error));
			}
		}) as Box<dyn FnMut(Event)>);
		let weak = Rc::downgrade(&state);
		let blocked = Closure::wrap(Box::new(move |_: Event| {
			if let Some(state) = weak.upgrade() {
				state.blocked.set(true);
				state.changed.notify_waiters();
			}
		}) as Box<dyn FnMut(Event)>);
		state.request.set_onsuccess(Some(success.as_ref().unchecked_ref()));
		state.request.set_onerror(Some(error.as_ref().unchecked_ref()));
		state.request.set_onblocked(Some(blocked.as_ref().unchecked_ref()));
		*state.callbacks.borrow_mut() = vec![success, error, blocked];
		*state.retained.borrow_mut() = Some(state.clone());
		Ok(state)
	}
	pub(super) async fn wait(&self) -> Result<(), Error> {
		loop {
			if let Some(outcome) = self.outcome.borrow().clone() {
				return outcome;
			}
			if self.blocked.get() {
				return Err(Error::Platform(
					"Rooms database deletion is pending in another tab; close that tab and retry Delete browser data"
						.into(),
				));
			}
			self.changed.notified().await;
		}
	}
	pub(super) fn profile(&self) -> Option<Rc<BrowserStorageFence>> {
		self.profile.borrow().clone()
	}

	pub(super) fn finished(&self) -> bool {
		self.finished.get()
	}

	fn finish(&self, outcome: Result<(), Error>) {
		self.finished.set(true);
		*self.outcome.borrow_mut() = Some(outcome);
		drop(self.claim.borrow_mut().take());
		drop(self.profile.borrow_mut().take());
		self.changed.notify_waiters();
		self.request.set_onsuccess(None);
		self.request.set_onerror(None);
		self.request.set_onblocked(None);
		self.callbacks.borrow_mut().clear();
		self.retained.borrow_mut().take();
	}
}
