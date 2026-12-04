use super::*;

/// A path resolves as Pi's tools resolve it.
#[test]
fn a_path_resolves_as_pi_resolves_it() {
	let dirs = Dirs {
		cwd: "/w".into(),
		home: Some("/home/pi".into()),
	};
	for (given, resolved) in [
		("a.rs", "/w/a.rs"),
		("./src/../a.rs", "/w/a.rs"),
		("/etc/x", "/etc/x"),
		("@a.rs", "/w/a.rs"),
		("~", "/home/pi"),
		("~/notes.md", "/home/pi/notes.md"),
		("~//etc/x", "/home/pi/etc/x"),
		("~/~/x", "/home/pi/~/x"),
		("file://localhost/x", "/x"),
		("~other", "/w/~other"),
		("a\u{00A0}b", "/w/a b"),
		("file:///tmp/a%20b", "/tmp/a b"),
		("../..", "/"),
	] {
		assert_eq!(dirs.absolute(given), resolved, "{given}");
	}
	let homeless = Dirs {
		cwd: "/w".into(),
		home: None,
	};
	assert_eq!(homeless.absolute("~/x"), "/w/~/x");
}

/// A patch names a file as git does: plain, with a tab after a name with
/// a space, or quoted with C escapes.
#[test]
fn a_patch_names_a_file_as_git_does() {
	assert_eq!(
		git_headers("/w/a.rs"),
		"diff --git /w/a.rs /w/a.rs\n--- /w/a.rs\n+++ /w/a.rs\n"
	);
	assert_eq!(
		git_headers("/w/a b"),
		"diff --git /w/a b /w/a b\n--- /w/a b\t\n+++ /w/a b\t\n"
	);
	assert_eq!(
		git_quoted("/w/\"q\"\\é\n\r\u{7}"),
		"\"/w/\\\"q\\\"\\\\\\303\\251\\n\\r\\a\""
	);
	assert!(git_headers("/w/a é").starts_with("diff --git \"/w/a \\303\\251\" "));
	assert!(git_headers("/w/a é").ends_with("\"/w/a \\303\\251\"\t\n"));
}
