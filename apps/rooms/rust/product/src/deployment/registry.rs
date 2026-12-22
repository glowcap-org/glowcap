//! Compile a declaration into deterministic dependency layers before effects.
//! A selection includes its transitive prerequisites, never its dependants.
use std::collections::BTreeMap;

pub struct Entry<T> {
	pub key: String,
	pub needs: Vec<String>,
	pub resource: T,
}

pub struct Registry<T> {
	entries: BTreeMap<String, (Vec<String>, T)>,
}

impl<T> Registry<T> {
	pub fn new() -> Self {
		Self {
			entries: BTreeMap::new(),
		}
	}
	pub fn register(&mut self, key: String, needs: Vec<String>, resource: T) -> Result<(), String> {
		use std::collections::btree_map::Entry as Slot;
		match self.entries.entry(key) {
			Slot::Vacant(slot) => {
				slot.insert((needs, resource));
				Ok(())
			}
			Slot::Occupied(slot) => Err(format!("duplicate resource {}", slot.key())),
		}
	}
	pub fn compile(self, selected: impl Fn(&str) -> bool) -> Result<Vec<Vec<Entry<T>>>, String> {
		// Keep the declaration in key order. Only indices pass through the
		// scheduler, including when two resources share a prerequisite.
		let index: BTreeMap<_, _> = self.entries.keys().enumerate().map(|(i, key)| (key, i)).collect();
		let mut children = vec![Vec::new(); index.len()];
		let mut pending = Vec::with_capacity(index.len());
		let mut order = Vec::with_capacity(index.len());
		for (i, (needs, _)) in self.entries.values().enumerate() {
			pending.push(needs.len());
			if needs.is_empty() {
				order.push(i);
			}
			for key in needs {
				let parent = index.get(key).ok_or_else(|| format!("missing resource {key}"))?;
				children[*parent].push(i);
			}
		}
		let mut depth = vec![0; index.len()];
		for next in 0..index.len() {
			let &i = order.get(next).ok_or("cyclic resource dependency")?;
			for &child in &children[i] {
				depth[child] = depth[child].max(depth[i] + 1);
				pending[child] -= 1;
				if pending[child] == 0 {
					order.push(child);
				}
			}
		}
		// In reverse order every dependant has already made its selection.
		let mut included: Vec<_> = self.entries.keys().map(|key| selected(key)).collect();
		for i in order.into_iter().rev() {
			included[i] = included[i] || children[i].iter().any(|&child| included[child]);
		}
		let mut layers = Vec::new();
		for (i, (key, (needs, resource))) in self.entries.into_iter().enumerate() {
			if included[i] {
				if layers.len() <= depth[i] {
					layers.resize_with(depth[i] + 1, Vec::new);
				}
				layers[depth[i]].push(Entry { key, needs, resource });
			}
		}
		Ok(layers)
	}
}
#[cfg(test)]
mod tests {
	use super::*;
	#[test]
	fn selecting_a_join_includes_both_paths_once_in_key_order() {
		let mut r = Registry::new();
		for (key, parents) in [
			("join", &["short", "long"][..]),
			("short", &["base"]),
			("long", &["mid"]),
			("mid", &["base"]),
			("base", &[]),
			("sibling", &["mid"]),
		] {
			r.register(key.into(), parents.iter().map(|s| s.to_string()).collect(), key)
				.unwrap();
		}
		let layers = r.compile(|key| key == "join").unwrap();
		let keys: Vec<Vec<_>> = layers
			.iter()
			.map(|layer| layer.iter().map(|entry| entry.resource).collect())
			.collect();
		assert_eq!(keys, [vec!["base"], vec!["mid", "short"], vec!["long"], vec!["join"]]);
	}
	#[test]
	fn validate_the_entire_registration_before_selecting_work() {
		let mut r = Registry::new();
		r.register("b".into(), vec!["a".into()], 2).unwrap();
		r.register("c".into(), vec![], 3).unwrap();
		r.register("a".into(), vec![], 1).unwrap();
		assert!(r.register("a".into(), vec![], 4).is_err());
		let layers = r.compile(|key| key == "b").unwrap();
		assert_eq!(layers.len(), 2);
		assert_eq!(layers[0][0].resource, 1);
		assert_eq!(layers[1][0].resource, 2);
		for dep in ["a", "missing"] {
			let mut r = Registry::new();
			r.register("a".into(), vec![dep.into()], ()).unwrap();
			assert!(r.compile(|_| false).is_err());
		}
	}
}
