//! Successor authorities. Every change to what the server made durable is a
//! new `Authority` validated against the document's relations, which the
//! adapter persists before installing, so a link is never handed out that a
//! restart would not answer.
use super::*;

impl Authority {
	/// Make `name` durable. Also issues a steward or a manager when asked,
	/// and files a managed room under its opaque id. The successor is `None`
	/// when nothing changes.
	pub fn remembered(
		&self,
		name: &str,
		steward: bool,
		manager: bool,
		managed: Option<Registration<'_>>,
	) -> Result<Option<Self>, Refusal> {
		let key = fold(name);
		let existing_managed = self.managed.get(&key);
		let needs_managed = managed.as_ref().is_some_and(|managed| {
			existing_managed.is_none_or(|held| held.name != managed.name || held.policy != managed.policy)
		});
		if self.linked.contains_key(&key)
			&& (!steward || self.has_steward(name))
			&& (!manager || self.has_manager(name))
			&& !needs_managed
		{
			return Ok(None);
		}
		if managed.is_some() && !RecoveryKey::accepts(name) {
			return Err(Refusal::plain("managed room state needs opaque room identity"));
		}
		if needs_managed && existing_managed.is_some() {
			return Err(Refusal::plain(
				"managed room creation does not replace existing room state",
			));
		}
		if !self.linked.contains_key(&key)
			&& !self.revoked.contains_key(&key)
			&& self.linked.len() + self.revoked.len() >= document::MAX_ROOM_LINKS
		{
			return Err(Refusal::coded(
				FailureCode::RoomLinksFull,
				format!(
					"this server has already made {} room names durable",
					document::MAX_ROOM_LINKS
				),
			));
		}
		let mut next = self.clone();
		if let Some(fresh) = self.fresh
			&& !self.linked.contains_key(&key)
			&& !self.revoked.contains_key(&key)
		{
			next.generations.insert(key.clone(), fresh);
		}
		if !next.linked.contains_key(&key) && next.revoked.contains_key(&key) {
			let generation = self.room_link_generation(name) + 1;
			if generation > MAX_SAFE {
				return Err(Refusal::plain(format!(
					"room \"{name}\" has exhausted link generations"
				)));
			}
			next.generations.insert(key.clone(), generation);
			next.revoked.remove(&key);
		}
		next.linked.insert(key.clone(), name.into());
		if steward && !next.has_steward(name) {
			let generation = next.stewards.get(&key).map_or(self.unissued(), |row| row.generation) + 1;
			if generation > MAX_SAFE {
				return Err(Refusal::plain(format!(
					"room \"{name}\" has exhausted stewardship generations"
				)));
			}
			next.stewards.insert(
				key.clone(),
				Issue {
					name: name.into(),
					generation,
					issued: true,
				},
			);
		}
		if manager && !next.has_manager(name) {
			let generation = next.managers.get(&key).map_or(self.unissued(), |row| row.generation) + 1;
			if generation > MAX_SAFE {
				return Err(Refusal::plain(format!("room \"{name}\" exhausted manager generations")));
			}
			next.managers.insert(
				key.clone(),
				Issue {
					name: name.into(),
					generation,
					issued: true,
				},
			);
		}
		if let Some(managed) = managed {
			if self.floor == MAX_SAFE {
				return Err(Refusal::plain(format!(
					"room \"{}\" exhausted public entrance generations",
					managed.name
				)));
			}
			next.file_managed(Managed {
				id: name.into(),
				name: managed.name.into(),
				generation: self.floor + 1,
				policy: managed.policy,
			});
		}
		Ok(Some(Self::admitted(next)?))
	}
	/// Change a managed room's public name and policy. `None` when it already
	/// stands that way.
	pub fn with_managed_room_policy(&self, id: &str, name: &str, policy: RoomPolicy) -> Result<Option<Self>, Refusal> {
		let key = fold(id);
		let Some(current) = self.managed.get(&key).filter(|_| self.has_manager(id)) else {
			return Err(Refusal::plain("this manager has no current managed room"));
		};
		if current.name == name && current.policy == policy {
			return Ok(None);
		}
		if current.generation == MAX_SAFE {
			return Err(Refusal::plain(format!(
				"room \"{}\" exhausted public entrance generations",
				current.name
			)));
		}
		let mut next = self.clone();
		next.managed.insert(
			key,
			Managed {
				id: current.id.clone(),
				name: name.into(),
				generation: current.generation + 1,
				policy,
			},
		);
		next.refile_managed();
		Ok(Some(Self::admitted(next)?))
	}
	/// Remember or take down a room's subject. `None` when nothing changes,
	/// including for a room this server has no durable name for.
	pub fn with_subject(&self, name: &str, subject: &Subject) -> Result<Option<Self>, Refusal> {
		let key = fold(name);
		let durable = match self.linked.get(&key) {
			Some(name) => name.clone(),
			None if RecoveryKey::accepts(name) => return Ok(None),
			None => name.into(),
		};
		if self.subjects.get(&key).is_some_and(|(_, held)| held == subject) {
			return Ok(None);
		}
		let mut next = self.clone();
		if subject.is_empty() {
			if next.subjects.remove(&key).is_none() {
				return Ok(None);
			}
		} else {
			if !next.subjects.contains_key(&key) && next.subjects.len() == document::MAX_ROOM_LINKS {
				return Err(Refusal::plain(format!(
					"this server remembers subjects for at most {} rooms",
					document::MAX_ROOM_LINKS
				)));
			}
			next.subjects.insert(key, (durable, subject.clone()));
		}
		Ok(Some(Self::admitted(next)?))
	}
	/// Take down the current room link. The name keeps its place in the
	/// bounded registry only while something still stands on it.
	pub fn with_room_link_revoked(&self, name: &str) -> Result<Self, Refusal> {
		let mut next = self.clone();
		next.revoke_room_link(name)?;
		next.release_if_bare(name);
		Self::admitted(next)
	}
	/// Invalidate the issued steward generation. Answers the next generation.
	pub fn with_steward_revoked(&self, name: &str) -> Result<(Self, u64), Refusal> {
		let mut next = self.clone();
		let generation = next.revoke_steward(name)?;
		Ok((Self::admitted(next)?, generation))
	}
	pub fn with_manager_revoked(&self, name: &str) -> Result<(Self, u64), Refusal> {
		let mut next = self.clone();
		let generation = next.revoke_manager(name)?;
		next.release_if_bare(name);
		Ok((Self::admitted(next)?, generation))
	}
	/// The highest generation a link under `key` was minted from, or `None`
	/// when the name holds no row. A managed room's generation mints no link.
	/// It dates the public entrance, and it starts again with the room.
	fn highest_held(&self, key: &str) -> Option<u64> {
		let link = (self.linked.contains_key(key) || self.revoked.contains_key(key))
			.then(|| self.generations.get(key).copied().unwrap_or(self.floor));
		let issues = [self.stewards.get(key), self.managers.get(key)];
		let issued = issues.into_iter().flatten().map(|row| row.generation);
		let managed = self.managed.contains_key(key).then_some(self.floor);
		link.into_iter().chain(issued).chain(managed).max()
	}
	/// Drop every row under `key`, whose highest generation is `highest`, and
	/// move the fresh generation above it. The name comes back as a new one,
	/// and no link minted for it afterward repeats one minted before.
	fn release(&mut self, key: &str, highest: u64) {
		self.fresh = Some(self.unissued().max(highest + 1));
		self.linked.remove(key);
		self.revoked.remove(key);
		self.generations.remove(key);
		self.stewards.remove(key);
		self.managers.remove(key);
		if self.managed.remove(key).is_some() {
			self.refile_managed();
		}
	}
	/// Release a name whose rows are only counters: its link is down, it
	/// issues no manager, and it files no managed room. A recovery key keeps
	/// its revoked link, which says the holder of the key makes the next one.
	/// A name at the last generation keeps its rows.
	fn release_if_bare(&mut self, name: &str) {
		let key = fold(name);
		let stands = self.linked.contains_key(&key)
			|| self.has_manager(name)
			|| self.managed.contains_key(&key)
			|| RecoveryKey::accepts(name);
		if !stands
			&& let Some(highest) = self.highest_held(&key)
			&& highest < MAX_SAFE
		{
			self.release(&key, highest);
		}
	}
	/// The revocations below change rows without validating, so a caller that
	/// composes several admits the whole successor once. A step between them
	/// can hold a state no document allows: a managed room whose link is down
	/// still keeps its subject until the room is forgotten.
	fn revoke_room_link(&mut self, name: &str) -> Result<(), Refusal> {
		let key = fold(name);
		let Some(held) = self.linked.remove(&key) else {
			return Err(Refusal::coded(
				FailureCode::NoSuchRoom,
				format!("this server has no room link for \"{name}\""),
			));
		};
		self.stewards.remove(&key);
		if RecoveryKey::accepts(&held) && !self.managed.contains_key(&key) {
			self.subjects.remove(&key);
		}
		self.revoked.insert(key, held);
		Ok(())
	}
	fn revoke_steward(&mut self, name: &str) -> Result<u64, Refusal> {
		let key = fold(name);
		let Some(existing) = self.stewards.get(&key).filter(|row| row.issued) else {
			return Err(Refusal::coded(
				FailureCode::NotSteward,
				format!("room \"{name}\" has no issued stewardship"),
			));
		};
		if existing.generation == MAX_SAFE {
			return Err(Refusal::plain(format!(
				"room \"{name}\" has exhausted stewardship generations"
			)));
		}
		let generation = existing.generation + 1;
		let held = existing.name.clone();
		self.stewards.insert(
			key,
			Issue {
				name: held,
				generation,
				issued: false,
			},
		);
		Ok(generation)
	}
	fn revoke_manager(&mut self, name: &str) -> Result<u64, Refusal> {
		let key = fold(name);
		let Some(existing) = self.managers.get(&key).filter(|row| row.issued) else {
			return Err(Refusal::plain(format!(
				"room \"{name}\" has no current manager capability"
			)));
		};
		if existing.generation == MAX_SAFE {
			return Err(Refusal::plain(format!("room \"{name}\" exhausted manager generations")));
		}
		let generation = existing.generation + 1;
		let held = existing.name.clone();
		self.managers.insert(
			key,
			Issue {
				name: held,
				generation,
				issued: false,
			},
		);
		Ok(generation)
	}
	/// Forget the room `name`: its room link, its moderator and manager
	/// links, its managed record, and its subject all go, and its place in the
	/// bounded registry is free. The fresh generation moves above every
	/// generation the name carried, so nothing minted after this repeats a
	/// link minted before. `None` when this server holds nothing under the
	/// name.
	pub fn with_room_forgotten(&self, name: &str) -> Result<Option<Self>, Refusal> {
		let key = fold(name);
		let mut next = self.clone();
		let described = next.subjects.remove(&key).is_some();
		match next.highest_held(&key) {
			None if !described => return Ok(None),
			None => {}
			Some(MAX_SAFE) => {
				return Err(Refusal::plain(format!("room \"{name}\" has exhausted its generations")));
			}
			Some(highest) => next.release(&key, highest),
		}
		Ok(Some(Self::admitted(next)?))
	}
	/// Rotate the secret and clear every authority row, keeping the Host
	/// identity and the subjects of public rooms. Old links derive from the
	/// retired secret and can never collide with what is minted after this.
	/// A link entrance, a steward, and a manager each hold their generation
	/// as a number. The floor moves above every generation cleared, so none
	/// issued before this reads as current again.
	pub fn factory_reset(&self, secret: [u8; KEY_BYTES]) -> Result<Self, Refusal> {
		let issues = self.stewards.values().chain(self.managers.values());
		let highest = (self.generations.values().copied())
			.chain(issues.map(|row| row.generation))
			.chain(self.managed.values().map(|room| room.generation))
			.fold(self.unissued(), u64::max);
		if highest == MAX_SAFE {
			return Err(Refusal::plain("this server has exhausted its generations"));
		}
		let mut next = self.clone();
		next.secret = secret;
		next.floor = highest + 1;
		next.fresh = None;
		next.linked.clear();
		next.revoked.clear();
		next.generations.clear();
		next.stewards.clear();
		next.managers.clear();
		next.managed.clear();
		next.managed_by_name.clear();
		next.publications.clear();
		next.subjects.retain(|_, (name, _)| !RecoveryKey::accepts(name));
		Ok(next)
	}
}
