//! One TCP pair and one independently checked receipt actor for both clients.
use crate::meter::Meter;
#[cfg(feature = "allocation-metrics")]
use crate::meter::NativeAllocator;
use crate::workflow::Row;
use glowcap::{Argument, Host, HostOptions, HostProfile, Ref};
use std::{cell::RefCell, rc::Rc, sync::Arc};

#[derive(Default, Clone, Copy)]
pub struct State {
	pub calls: usize,
	pub effects: usize,
	pub last_call: Option<Row>,
}
#[derive(Default)]
pub struct Effects {
	pub state: State,
	pub refuse_poll: bool,
	last: Option<(i64, String)>,
}
pub struct Pair {
	pub connection: crate::connection::Pair,
	pub target: Ref,
	pub effects: Rc<RefCell<Effects>>,
	observer: Option<crate::wire::Observer>,
}
impl Pair {
	pub async fn open(_meter: Arc<Meter>, observe: bool) -> Self {
		#[cfg(feature = "allocation-metrics")]
		let context = glowcap::Context::with_allocator(Box::new(NativeAllocator(_meter))).unwrap();
		let options = HostOptions::with_profile(HostProfile::Interop);
		#[cfg(feature = "allocation-metrics")]
		let host = Host::new_in(&context, options).unwrap();
		#[cfg(not(feature = "allocation-metrics"))]
		let host = Host::with_options(options).unwrap();
		let child = host.spawn(|_, _| Ok(Argument::Void)).unwrap();
		let effects = Rc::new(RefCell::new(Effects::default()));
		let received = effects.clone();
		host.publish("bench", move || {
			let child = child.clone();
			let received = received.clone();
			Box::new(move |verb, args| {
				let mut actor = received.borrow_mut();
				actor.state.calls += 1;
				match verb {
					None => {
						assert_eq!(args.len(), 1);
						assert_eq!(args[0].as_str(), Some("benchmark input"));
						actor.state.last_call = Some(Row::Ordinary);
						Ok(Argument::String("benchmark reply".into()))
					}
					Some("mutation-sequence") => {
						assert!(args.is_empty());
						actor.state.last_call = Some(Row::Preparation);
						Ok(((actor.state.effects + 1) as i64).into())
					}
					Some("mutate") => {
						assert_eq!(args.len(), 3);
						let sequence = args[0].as_i64().unwrap();
						assert_eq!(args[1].as_str(), Some("add"));
						assert_eq!(args[2].as_str(), Some("benchmark input"));
						actor.state.last_call = Some(Row::Submission);
						if let Some((previous, text)) = &actor.last
							&& sequence == *previous
						{
							assert_eq!(args[2].as_str(), Some(text.as_str()));
							actor.state.last_call = Some(Row::Replay);
							return Ok((&child).into());
						}
						assert_eq!(sequence, (actor.state.effects + 1) as i64);
						actor.state.effects += 1;
						actor.last = Some((sequence, args[2].as_str().unwrap().to_owned()));
						Ok((&child).into())
					}
					Some("poll") => {
						assert!(args.is_empty());
						actor.state.last_call = Some(if actor.refuse_poll {
							Row::Refusal
						} else {
							Row::Observation
						});
						Ok(crate::observation::reply(actor.refuse_poll))
					}
					Some("wide") => {
						crate::workflow::check_wide(args);
						actor.state.last_call = Some(Row::Wide);
						Ok(Argument::Void)
					}
					Some("wide-reply") => {
						assert!(args.is_empty());
						actor.state.last_call = Some(Row::WideReply);
						Ok(crate::workflow::wide_reply())
					}
					_ => panic!("unexpected benchmark call"),
				}
			})
		})
		.unwrap();
		#[cfg(feature = "allocation-metrics")]
		let client_host = Host::new_in(&context, options).unwrap();
		#[cfg(not(feature = "allocation-metrics"))]
		let client_host = Host::with_options(options).unwrap();
		let (connection, observer) = if observe {
			let (pair, observer) = crate::wire::Observer::open(&host, &client_host).await;
			(pair, Some(observer))
		} else {
			(
				crate::connection::Pair::open_with_client(&host, &client_host).await,
				None,
			)
		};
		let negotiated = connection.client.profile().unwrap();
		assert_eq!(negotiated.codec, options.codec);
		assert_eq!(negotiated.captp_version, options.captp_version);
		let target = connection.client.fetch("bench").await.unwrap();
		Self {
			connection,
			target,
			effects,
			observer,
		}
	}
	#[cfg(feature = "allocation-metrics")]
	pub fn start_wire(&self) {
		self.observer.as_ref().unwrap().start();
	}
	pub async fn close(self) -> Option<crate::wire::Counts> {
		drop(self.target);
		if let Some(observer) = &self.observer {
			observer.closing();
		}
		self.connection.close().await;
		match self.observer {
			Some(observer) => Some(observer.close().await),
			None => None,
		}
	}
}
