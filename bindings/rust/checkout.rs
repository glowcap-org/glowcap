//! Whether this crate builds from a glowcap checkout.

use std::path::{Path, PathBuf};

/// The checkout this crate builds from. Only this binding's own position in a
/// checkout counts, the directory that holds `package_copy`, its copy of the
/// contract, under a root that holds both `markers`. A search through every
/// directory above would let whoever can write to one of them, such as a shared
/// temporary directory holding an unpacked crate, supply the libraries this
/// build links.
pub fn find_dev_root(manifest_dir: &Path, package_copy: &str, markers: [&str; 2]) -> Option<PathBuf> {
	let position = Path::new(package_copy).parent()?;
	if !manifest_dir.ends_with(position) {
		return None;
	}
	let root = manifest_dir.ancestors().nth(position.components().count())?;
	markers
		.iter()
		.all(|marker| root.join(marker).is_file())
		.then(|| root.to_path_buf())
}

#[cfg(test)]
mod tests {
	use super::find_dev_root;
	use serde_json::Value;
	use std::path::Path;

	/// The cases every binding's resolver answers alike.
	#[test]
	fn a_crate_is_in_a_checkout_only_at_its_own_position() {
		let contract: Value = serde_json::from_str(include_str!("c-abi-resolve.json")).unwrap();
		let copies = contract["package_copies"].as_object().unwrap();
		let copy = copies["rust"].as_str().unwrap();
		let siblings: Vec<&str> = copies
			.iter()
			.filter(|(binding, _)| *binding != "rust")
			.map(|(_, copy)| Path::new(copy.as_str().unwrap()).parent().unwrap().to_str().unwrap())
			.collect();
		let markers = ["checkout_marker", "version_header"].map(|field| contract[field].as_str().unwrap());
		let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
		let root = manifest_dir.ancestors().nth(2).expect("the crate sits two levels down");
		assert_eq!(find_dev_root(manifest_dir, copy, markers).as_deref(), Some(root));

		let cases = std::fs::read_to_string(root.join("tools/c-abi/c-abi-resolve-cases.json")).unwrap();
		let cases: Value = serde_json::from_str(&cases).unwrap();
		for case in cases["checkout_cases"].as_array().unwrap() {
			let location = case["package"].as_str().unwrap().replace("{position}", "bindings/rust");
			let expected = case["checkout"].as_bool().unwrap().then_some(root);
			let expand: &[&str] = if location.contains("{sibling}") {
				&siblings
			} else {
				&[""]
			};
			for sibling in expand {
				let package = root.join(location.replace("{sibling}", sibling));
				let found = find_dev_root(&package, copy, markers);
				assert_eq!(found.as_deref(), expected, "{} {sibling}", case["id"]);
			}
		}
	}
}
