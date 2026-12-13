//! An attached browser asks its workspace to recover turns without learning
//! the credentials the workspace presents to their issuers.
use super::{Session, State, content::refuse, continuation, deferred, records, recovery_access};
use crate::entropy::{Entropy, EntropyUnavailable};
use glowcap::{
	Argument, Ref, Resolver, Result,
	loam::{Call, Invocation, ReadInterface, ReadMethod, Requirement},
};
use rooms_application::content::{permissions::Permission, session::records::continuation::Route};
use rooms_glowcap::client::{
	Deadline, Tasks,
	direct::continuation::{RECOVER, read_route},
	workspace::Workspace,
};
use std::{
	cell::RefCell,
	rc::{Rc, Weak},
};
use tokio::sync::oneshot;

const MAX_RECOVERIES: usize = 4;
const READ_START_MS: u64 = 3_000;
const CHECK_MS: u64 = 1_000;

#[derive(Clone)]
struct OwnerEntropy(Rc<RefCell<dyn Entropy>>);

impl Entropy for OwnerEntropy {
	fn fill(&mut self, destination: &mut [u8]) -> std::result::Result<(), EntropyUnavailable> {
		self.0.borrow_mut().fill(destination)
	}
}

pub(super) struct Owner<P: Tasks> {
	entropy: RefCell<Option<OwnerEntropy>>,
	spare: RefCell<Vec<Reader>>,
	waits: Rc<deferred::Waits<P>>,
}

impl<P: Tasks> Owner<P> {
	pub(super) fn new() -> Self {
		Self {
			entropy: RefCell::new(None),
			spare: RefCell::new(Vec::new()),
			waits: deferred::Waits::new(MAX_RECOVERIES),
		}
	}

	pub(super) fn close(&self) {
		self.entropy.borrow_mut().take();
		self.spare.borrow_mut().clear();
		self.waits.cancel();
	}
}

impl<P: Tasks + Deadline + Clone + 'static> Session<P> {
	/// Let attached workspace uses request recovery. The embedding supplies
	/// cryptographic entropy owned by this workspace.
	pub fn enable_direct_recovery(&self, entropy: impl Entropy + 'static) -> Result<()> {
		let owner = &self.state;
		if owner.closing.get() || owner.recovery.entropy.borrow().is_some() {
			return Err(refuse("direct continuation recovery is already enabled or closing"));
		}
		stock(owner)?;
		*owner.recovery.entropy.borrow_mut() = Some(OwnerEntropy(Rc::new(RefCell::new(entropy))));
		Ok(())
	}
}

type Read = Rc<RefCell<Option<oneshot::Sender<Resolver>>>>;

struct Reader {
	actor: Ref,
	read: Read,
}

fn stock<P: Tasks + Deadline + Clone + 'static>(owner: &State<P>) -> Result<()> {
	let mut spare = owner.recovery.spare.borrow_mut();
	while spare.len() < MAX_RECOVERIES {
		let host = owner.writer.host.clone();
		let read: Read = Rc::new(RefCell::new(None));
		let request = read.clone();
		let actor = host.clone().spawn(move |verb, args| {
			if verb != Some(RECOVER) || !args.is_empty() {
				return Err("a direct recovery reader takes only its next result".into());
			}
			let mut request = request.borrow_mut();
			if request.as_ref().is_none_or(oneshot::Sender::is_closed) {
				return Err("the direct recovery reader ended".into());
			}
			let reply = host
				.defer_turn_if_answer()
				.map_err(|error| error.to_string())?
				.ok_or("the direct recovery reader requires an answer")?;
			let send = request.take().ok_or("the direct recovery reader ended")?;
			send.send(reply).map_err(|_| "the direct recovery reader ended")?;
			Ok(Argument::Void)
		})?;
		spare.push(Reader { actor, read });
	}
	Ok(())
}

fn restock<P: Tasks + Deadline + Clone + 'static>(weak: &Weak<State<P>>) {
	if let Some(owner) = weak.upgrade()
		&& !owner.closing.get()
		&& let Err(error) = stock(&owner)
	{
		owner.writer.report("direct recovery readers", &error);
	}
}

pub(super) fn requirement(input: Invocation<'_>) -> Result<Requirement> {
	read_route(input.args).ok_or_else(|| refuse("two exact direct continuation coordinates are required"))?;
	Requirement::new(&[Permission::InteractWorkspace.key()], &[])
}

pub(super) fn open<P: Tasks + Deadline + Clone + 'static>(
	owner: &Rc<State<P>>,
	call: &mut Call<'_>,
	input: Invocation<'_>,
) -> Result<Argument> {
	let route =
		read_route(input.args).ok_or_else(|| refuse("two exact direct continuation coordinates are required"))?;
	continuation::installed(&records::metadata(input)?.intent, route)?;
	let grant = recovery_access::posting_grant(call)?;
	let source = call.source()?;
	let mut entropy = owner
		.recovery
		.entropy
		.borrow()
		.clone()
		.ok_or_else(|| refuse("direct continuation recovery is unavailable on this workspace"))?;
	let permit = owner
		.recovery
		.waits
		.permit()
		.ok_or_else(|| refuse("direct continuation recovery is busy"))?;
	let weak = Rc::downgrade(owner);
	let mut spare = owner.recovery.spare.borrow_mut();
	let Some(Reader { actor, read }) = spare.pop() else {
		// A failed replenishment can leave no reader to finish and refill
		// the pool. Actors must be spawned outside this turn.
		permit.run(&owner.platform, async move { restock(&weak) });
		return Err(refuse("direct continuation recovery reader is unavailable"));
	};
	let methods = [ReadMethod {
		verb: RECOVER,
		results: &[],
	}];
	let disclosed = match call.disclose_reads_copying(&actor, &[ReadInterface { methods: &methods }], 0) {
		Ok(disclosed) => disclosed,
		Err(error) => {
			spare.push(Reader { actor, read });
			return Err(error);
		}
	};
	let (send, receive) = oneshot::channel();
	*read.borrow_mut() = Some(send);
	let platform = owner.platform.clone();
	permit.run(&owner.platform, async move {
		if let Some(Ok(mut reply)) = platform.within(READ_START_MS, receive).await
			&& let Some(owner) = weak.upgrade()
		{
			let result = recover(owner.clone(), source, route, grant, &mut entropy).await;
			if let Err(error) = deferred::settle(&mut reply, result.map_err(|error| deferred::line(&error))) {
				owner.writer.report("answer a direct recovery reader", &error);
			}
		}
		read.borrow_mut().take();
		restock(&weak);
	});
	Ok(Argument::Reference(disclosed))
}

async fn recover<P: Tasks + Deadline + Clone + 'static>(
	owner: Rc<State<P>>,
	source: Ref,
	route: Route,
	grant: [u8; 33],
	entropy: &mut dyn Entropy,
) -> Result<Argument> {
	let workspace = Workspace::local(owner.writer.host.clone(), owner.platform.clone(), source);
	let session = Session { state: owner };
	let check = || async {
		let current = session
			.state
			.platform
			.within(CHECK_MS, session.direct_recovery_grant(&workspace, Some(route)))
			.await
			.ok_or_else(|| refuse("the attached direct route was not confirmed"))??;
		if current != grant {
			return Err(refuse("the direct continuation posting grant changed"));
		}
		Ok(())
	};
	check().await?;
	let start = session.state.platform.monotonic_millis();
	let recovered = session
		.recover_direct_continuations(&workspace, route, grant, entropy, start)
		.await?;
	check().await?;
	Ok(continuation::Recovery::project(recovered).argument())
}
