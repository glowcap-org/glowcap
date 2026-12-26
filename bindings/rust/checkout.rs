//! Whether this crate builds from a glowcap checkout.

use std::path::{Path, PathBuf};

/// The checkout this crate builds from. Only the crate's own position inside
/// a checkout counts. A search through every directory above would let whoever
/// can write to one of them, such as a shared temporary directory holding an
/// unpacked crate, supply the libraries this build links.
pub fn find_dev_root(manifest_dir: &Path) -> Option<PathBuf> {
	// Where this crate sits inside a glowcap checkout.
	if !manifest_dir.ends_with("bindings/rust") {
		return None;
	}
	let root = manifest_dir.parent()?.parent()?;
	(root.join("build.zig").is_file() && root.join("include/glowcap_ocapn.h").is_file()).then(|| root.to_path_buf())
}

#[cfg(test)]
mod tests {
	use super::find_dev_root;
	use std::fs;
	use std::path::Path;

	#[test]
	fn this_crate_finds_the_checkout_it_sits_in() {
		let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
		let root = manifest_dir
			.parent()
			.and_then(Path::parent)
			.expect("the crate sits two levels down");
		assert_eq!(find_dev_root(manifest_dir).as_deref(), Some(root));
	}

	#[test]
	fn a_directory_above_an_unpacked_crate_is_not_its_checkout() {
		let planted = std::env::temp_dir().join(format!("glowcap-planted-checkout-{}", std::process::id()));
		let unpacked = planted.join("registry/src/glowcap-0.1.0");
		let positioned = planted.join("bindings/rust");
		for directory in [&unpacked, &positioned, &planted.join("include")] {
			fs::create_dir_all(directory).expect("create the fixture");
		}
		fs::write(planted.join("build.zig"), "").expect("write the fixture");
		fs::write(planted.join("include/glowcap_ocapn.h"), "").expect("write the fixture");
		let found = (find_dev_root(&unpacked), find_dev_root(&positioned));
		fs::remove_dir_all(&planted).expect("remove the fixture");
		assert_eq!(found, (None, Some(planted)));
	}
}
