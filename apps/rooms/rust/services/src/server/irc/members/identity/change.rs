//! An admitted identity change belongs to one network incarnation, not to
//! whichever channel happened to receive the form. One that fails is answered
//! at once, and the prior identity then links again as it does when a linked
//! member returns. The member can stop a link they are still waiting for.
use super::*;
use rooms_application::server::irc::{gateway::Identity as Claimed, registration::SaslPlain};
use tokio::sync::oneshot;

/// One member's identity on one network, as a change that holds its gate found
/// it. Nothing is changed once that identity has ended.
struct Change<'a> {
	shared: &'a Shared,
	connection: u64,
	network: String,
	incarnation: u64,
}
/// What a member asks of their identity on one network.
pub(in crate::server::irc::members) enum Asked {
	/// Link as this identity.
	Link(seat::Identity),
	/// Stop the link being made. A change puts back the identity it replaced.
	/// A link a returning member's page began leaves them off IRC until they
	/// link again. A link already made stays.
	Cancel,
	/// Leave IRC until the member links again, and forget the login.
	Disconnect,
}
fn ended() -> String {
	"this IRC identity ended".into()
}
impl Change<'_> {
	/// Hold the identity as `nick`, `sasl` and `enabled` say it should be.
	fn hold(&self, state: &State, nick: &str, sasl: Option<SaslPlain>, enabled: bool) -> Result<(), String> {
		let mut core = state.irc.core.borrow_mut();
		let claimed = core
			.identity_mut(self.connection, &self.network)
			.filter(|claimed| claimed.incarnation == self.incarnation)
			.ok_or_else(ended)?;
		claimed.irc_nick = nick.into();
		claimed.sasl = sasl;
		claimed.enabled = enabled;
		Ok(())
	}
	fn current(&self, state: &State) -> bool {
		state
			.irc
			.core
			.borrow()
			.identity(self.connection, &self.network)
			.is_some_and(|claimed| claimed.incarnation == self.incarnation)
	}
	/// The link was made, so it is what a returning member finds.
	fn keep(&self, state: &State) {
		if let Some(member) = state.claimant(self.connection) {
			state
				.irc
				.core
				.borrow_mut()
				.keep_identity(self.connection, &self.network, member);
		}
	}
	fn detach(&self) -> Option<Rc<Identity>> {
		detach(&mut self.shared.borrow_mut(), self.connection, &self.network)
	}
	async fn close(&self, old: Option<Rc<Identity>>, closing: &str) {
		if let Some(old) = old
			&& let Err(reason) = old.member.close().await
		{
			trouble(&self.shared.borrow(), closing, reason);
		}
	}
	/// Take the member off IRC as `held`, which links again when they ask. The
	/// room says so before the connection closes, so its end is no news to it.
	async fn rest(&self, held: Claimed) -> Result<(), String> {
		let old = {
			let mut state = self.shared.borrow_mut();
			let nick = held.irc_nick;
			self.hold(&state, &nick, held.sasl, false)?;
			let old = detach(&mut state, self.connection, &self.network);
			show_all(&state, self.connection, &self.network, Phase::Rooms, Some(&nick));
			old
		};
		self.close(old, "closing the prior IRC identity").await;
		Ok(())
	}
	/// Take the member off IRC because they asked, so their next page begins no
	/// link. That is settled first, because they may be gone by the time the
	/// connection has closed.
	async fn leave(&self, held: Claimed) -> Result<(), String> {
		{
			let state = self.shared.borrow();
			if let Some(member) = state.claimant(self.connection) {
				state.irc.core.borrow_mut().forget_kept(&self.network, member);
			}
		}
		self.rest(held).await
	}
	/// Link again as `prior`, the way a linked member who returns is. That says
	/// in the room why it failed, and can be cancelled on its own.
	async fn restore(&self, prior: Claimed) {
		self.close(self.detach(), "closing the failed IRC identity").await;
		let mut state = self.shared.borrow_mut();
		if self.hold(&state, &prior.irc_nick, prior.sasl, true).is_err() {
			return;
		}
		show_all(
			&state,
			self.connection,
			&self.network,
			Phase::Connecting,
			Some(&prior.irc_nick),
		);
		for (publication, seat) in seats(&state, self.connection, &self.network) {
			start(&mut state, publication, seat);
		}
	}
	/// Link as the identity now held, until `stopped` hears the member stop it.
	async fn link(&self, stopped: oneshot::Receiver<()>) -> Result<(), String> {
		let opened = {
			let mut state = self.shared.borrow_mut();
			let next = seats(&state, self.connection, &self.network).into_iter().next();
			match next {
				Some((publication, seat)) => open(&mut state, &publication, &seat),
				None => Err("this IRC identity has no remaining participant".into()),
			}
		};
		let linked = match opened {
			Ok(identity) => tokio::select! {
				biased;
				joined = join_all(self.shared, self.connection, &self.network, identity) => joined,
				Ok(()) = stopped => Err("this IRC link was cancelled".into()),
			},
			Err(reason) => Err(reason),
		};
		stop(&mut self.shared.borrow_mut(), self.connection, &self.network);
		linked
	}
	/// Hear the member stop the link about to be made.
	fn stoppable(&self, state: &mut State) -> oneshot::Receiver<()> {
		let (stop, stopped) = oneshot::channel();
		state.irc.linking.retain(|_, stop| !stop.is_closed());
		state.irc.linking.insert((self.connection, self.network.clone()), stop);
		stopped
	}
}
/// Whether this member has a link still being made that they can stop.
pub(in crate::server::irc::members) fn stoppable(state: &State, connection: u64, network: &str) -> bool {
	let changing = state
		.irc
		.linking
		.get(&(connection, network.into()))
		.is_some_and(|stop| !stop.is_closed());
	changing || status(state, connection, network) == Some(Status::Starting)
}
/// How far the member's connection to the network has come. One that has only
/// started is on IRC nowhere, so ending it takes nothing away.
fn status(state: &State, connection: u64, network: &str) -> Option<Status> {
	let identity = state.irc.identities.get(&(connection, network.into()))?;
	Some(identity.member.changes().borrow().clone())
}
/// Stop the change this member is waiting for. Answers whether there was one.
fn stop(state: &mut State, connection: u64, network: &str) -> bool {
	state
		.irc
		.linking
		.remove(&(connection, network.into()))
		.is_some_and(|stop| stop.send(()).is_ok())
}

/// Do what the member `asked`. A change that fails or is cancelled is answered,
/// and then they link again as they were.
pub(in crate::server::irc::members) async fn change(
	shared: &Shared,
	publication: &Rc<Publication>,
	seat: &Rc<Seat>,
	asked: Asked,
) -> Result<(), String> {
	let (network, gate) = {
		let mut state = shared.borrow_mut();
		valid(&state, publication, seat)?;
		let network = network(&state, publication)?;
		if matches!(asked, Asked::Cancel) && stop(&mut state, seat.connection, &network) {
			return Ok(());
		}
		let gate = gate(&mut state, seat.connection, &network);
		(network, gate)
	};
	let _held = gate.lock_owned().await;
	let (change, prior) = {
		let state = shared.borrow();
		valid(&state, publication, seat)?;
		let core = state.irc.core.borrow();
		let prior: Claimed = core.identity(seat.connection, &network).ok_or_else(ended)?.clone();
		let change = Change {
			shared,
			connection: seat.connection,
			network,
			incarnation: prior.incarnation,
		};
		(change, prior)
	};
	let replacement = match asked {
		Asked::Link(replacement) => replacement,
		Asked::Cancel => {
			let status = status(&shared.borrow(), change.connection, &change.network);
			return match status {
				Some(Status::Starting) => change.leave(prior).await,
				Some(Status::Registered(nick)) => Err(format!("you are already on IRC as {nick}")),
				Some(Status::Ended(_)) | None => Ok(()),
			};
		}
		Asked::Disconnect => return change.leave(Claimed { sasl: None, ..prior }).await,
	};
	let stopped = change.stoppable(&mut shared.borrow_mut());
	change.close(change.detach(), "closing the prior IRC identity").await;
	change.hold(&shared.borrow(), &replacement.nick, replacement.sasl, true)?;
	let linked = change.link(stopped).await;
	if !change.current(&shared.borrow()) {
		return linked.and_then(|()| Err(ended()));
	}
	match linked {
		Ok(()) => change.keep(&shared.borrow()),
		Err(_) if prior.enabled => change.restore(prior).await,
		Err(_) => change.rest(prior).await?,
	}
	linked
}
