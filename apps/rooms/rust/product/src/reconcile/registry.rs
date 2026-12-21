//! Compile a declaration into deterministic dependency layers before effects.
//! A selection includes its transitive prerequisites, never its dependants.
use std::collections::{BTreeMap, BTreeSet};

pub struct Entry<T> {
	pub key: String,
	pub needs: Vec<String>,
	pub resource: T,
}

pub struct Registry<T> {
	entries: BTreeMap<String, Entry<T>>,
}

impl<T> Registry<T> {
	pub fn new() -> Self {
		Self {
			entries: BTreeMap::new(),
		}
	}
	pub fn register(&mut self, key: String, needs: Vec<String>, resource: T) -> Result<(), String> {
		use std::collections::btree_map::Entry as Slot;
		let Slot::Vacant(slot) = self.entries.entry(key.clone()) else {
			return Err(format!("duplicate resource {key}"));
		};
		slot.insert(Entry { key, needs, resource });
		Ok(())
	}
	pub fn entries(&self) -> impl Iterator<Item = &Entry<T>> {
		self.entries.values()
	}
	pub fn compile(self, selected: impl Fn(&str) -> bool) -> Result<Vec<Vec<Entry<T>>>, String> {
		let mut included = BTreeSet::new();
		let mut stack: Vec<_> = self.entries.keys().filter(|k| selected(k)).collect();
		while let Some(key) = stack.pop() {
			if included.insert(key.clone()) {
				let entry = self.entries.get(key).ok_or_else(|| format!("missing resource {key}"))?;
				stack.extend(&entry.needs);
			}
		}
		let mut edges = BTreeMap::<String, Vec<String>>::new();
		let mut counts = BTreeMap::new();
		let mut ready = BTreeSet::new();
		for (key, entry) in &self.entries {
			counts.insert(key.clone(), entry.needs.len());
			if entry.needs.is_empty() {
				ready.insert(key.clone());
			}
			for dep in &entry.needs {
				edges.entry(dep.clone()).or_default().push(key.clone());
			}
		}
		let mut entries = self.entries;
		let mut layers = Vec::new();
		while !ready.is_empty() {
			let mut layer = Vec::new();
			for key in std::mem::take(&mut ready) {
				for child in edges.remove(&key).unwrap_or_default() {
					let count = counts.get_mut(&child).ok_or("missing registered child")?;
					*count -= 1;
					if *count == 0 {
						ready.insert(child);
					}
				}
				let entry = entries.remove(&key).ok_or("missing ready resource")?;
				if included.contains(&key) {
					layer.push(entry);
				}
			}
			if !layer.is_empty() {
				layers.push(layer);
			}
		}
		if !entries.is_empty() {
			return Err("cyclic or missing resource dependency".into());
		}
		Ok(layers)
	}
}
#[cfg(test)]
mod tests {
	use super::*;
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
