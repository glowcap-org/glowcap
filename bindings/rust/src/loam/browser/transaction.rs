//! Keep the callback alive through IndexedDB's terminal event and
//! reconcile its typed refusal with the database's commit outcome.
use super::super::{FULL, invalid};
use super::{Storage, js_error, plan::Plan, settled};
use crate::Result;
use js_sys::{Function, Promise, Reflect};
use std::{cell::RefCell, rc::Rc};
use wasm_bindgen::{JsCast, JsValue, closure::Closure, prelude::*};

#[wasm_bindgen(module = "/src/loam/browser/storage.js")]
extern "C" {
	#[wasm_bindgen(catch, js_name = execute)]
	fn js_execute(owner: &JsValue, write: bool, step: &Function) -> std::result::Result<Promise, JsValue>;
}

pub(super) struct Terminal {
	pub(super) outcome: u32,
	pub(super) failure: Option<crate::Error>,
}
impl Terminal {
	const QUOTA: u32 = 3;

	fn parse(result: &JsValue, write: bool) -> Result<Self> {
		let outcome = Reflect::get(result, &"outcome".into())
			.map_err(js_error)?
			.as_f64()
			.ok_or_else(|| invalid("invalid browser transaction outcome"))?;
		if outcome != 0.0 && outcome != 1.0 && outcome != 2.0 && !(write && outcome == f64::from(Self::QUOTA)) {
			return Err(invalid("invalid browser transaction outcome"));
		}
		let error = Reflect::get(result, &"error".into())
			.map_err(js_error)?
			.as_string()
			.ok_or_else(|| invalid("invalid browser transaction error"))?;
		Ok(Terminal {
			outcome: outcome as u32,
			failure: if outcome == f64::from(Self::QUOTA) {
				Some(crate::Error::with_detail(FULL, error))
			} else {
				(!error.is_empty()).then(|| invalid(&error))
			},
		})
	}

	// IndexedDB aborts both a quota failure and a plan the portable
	// account refused. Only the first has a database quota outcome.
	pub(super) fn full(&self) -> bool {
		self.failure.as_ref().is_some_and(|error| error.code == FULL)
	}
}
impl Storage {
	pub(super) async fn transaction(
		&self,
		write: bool,
		mut evaluate: impl FnMut(&mut Plan) -> Result<i32> + 'static,
	) -> Terminal {
		let mut plan = match Plan::new(self.limit, write, Rc::clone(&self.statistics)) {
			Ok(plan) => plan,
			Err(error) => {
				return Terminal {
					outcome: 1,
					failure: Some(error),
				};
			}
		};
		// JavaScript observes the refusal to abort its transaction. Keep the
		// original typed error in Rust until that terminal event; stringifying it
		// cannot erase NotFound, capacity, or corruption distinctions at recovery.
		let failure = Rc::new(RefCell::new(None));
		let callback_failure = Rc::clone(&failure);
		let entries = Rc::clone(&self.statistics);
		let step = Closure::wrap(Box::new(
			move |rows: JsValue, key: JsValue, value: JsValue, cursor: bool| -> std::result::Result<JsValue, JsValue> {
				entries.borrow_mut().count_callback();
				let apply = || -> Result<JsValue> {
					if cursor {
						plan.input_cursor(rows, key, value)?;
					} else {
						plan.input(rows, key, value)?;
					}
					let code = evaluate(&mut plan)?;
					plan.output(code)
				};
				apply().map_err(|error| {
					let message = JsValue::from_str(&error.to_string());
					*callback_failure.borrow_mut() = Some(error);
					message
				})
			},
		)
			as Box<dyn FnMut(JsValue, JsValue, JsValue, bool) -> std::result::Result<JsValue, JsValue>>);
		let terminal = async {
			{
				// A transaction is counted where it crosses into JavaScript.
				let mut statistics = self.statistics.borrow_mut();
				statistics.transactions = statistics.transactions.saturating_add(1);
				statistics.count_js_call();
			}
			let promise = js_execute(&self.owner, write, step.as_ref().unchecked_ref()).map_err(js_error)?;
			let result = settled(&self.statistics, promise).await.map_err(js_error)?;
			// A malformed response cannot establish non-commit.
			let parsed = Terminal::parse(&result, write);
			Ok(parsed.unwrap_or_else(|error| Terminal {
				outcome: if write { 2 } else { 1 },
				failure: Some(error),
			}))
		}
		.await;
		let mut terminal = match terminal {
			Ok(result) => result,
			Err(error) => Terminal {
				outcome: 1,
				failure: Some(error),
			},
		};
		if let Some(error) = failure.borrow_mut().take() {
			// A synchronous put can fail its callback and abort the
			// transaction for quota. Keep the storage outcome primary.
			terminal.failure = Some(match terminal.failure {
				Some(quota) if terminal.outcome == Terminal::QUOTA => quota.with_secondary(error),
				_ => error,
			});
		}
		terminal
	}
}
