use super::*;
use rooms_testing::scratch::Scratch;

#[test]
fn dropping_the_service_lock_releases_inherited_descriptors() {
	let temp = Scratch::create("service-lock-release");
	let file = temp.join("bot.service");
	let directory = prepare(&file, 0).unwrap();
	let inherited = directory.0.as_ref().try_clone().unwrap();
	assert!(lock_existing(&file).is_err());
	drop(directory);
	assert!(lock_existing(&file).unwrap().is_some());
	drop(inherited);
}

#[test]
fn removal_restores_an_edit_that_landed_after_the_ownership_check() {
	let temp = Scratch::create("service-remove-edit");
	let file = temp.join("bot.service");
	let editor = temp.join("editor");
	let directory = prepare(&file, 0).unwrap();
	fs::write(&file, b"generated").unwrap();
	fs::write(&editor, b"my edits").unwrap();
	let result = remove(&directory, &file, |original| {
		fs::rename(&editor, &file).unwrap();
		original == b"generated"
	});
	assert!(result.is_err());
	assert_eq!(fs::read(&file).unwrap(), b"my edits");
	assert!(!recovery_directory(&file).exists());
}

#[test]
fn interrupted_capture_reports_the_preserved_file_on_every_retry() {
	let temp = Scratch::create("service-remove-interrupted");
	let file = temp.join("bot.service");
	let directory = prepare(&file, 0).unwrap();
	let recovery = recovery_directory(&file);
	fs::create_dir(&recovery).unwrap();
	let captured = recovery.join("original");
	fs::write(&captured, b"my edits").unwrap();
	drop(directory);
	for replacement in [false, true] {
		if replacement {
			fs::write(&file, b"new edit").unwrap();
		}
		for error in [lock_existing(&file).unwrap_err(), prepare(&file, 0).unwrap_err()] {
			assert!(error.to_string().contains(captured.to_str().unwrap()));
		}
		assert_eq!(fs::read(&captured).unwrap(), b"my edits");
		if replacement {
			assert_eq!(fs::read(&file).unwrap(), b"new edit");
		}
	}
}
