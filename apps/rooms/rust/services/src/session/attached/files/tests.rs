use super::*;
use rooms_testing::scratch::Scratch;
use std::cell::Cell;
use tokio::sync::Notify;

/// A stop that ends while the second span is read is reported at that read,
/// and the write's cleanup leaves neither the destination nor its sibling.
#[tokio::test]
async fn a_read_stopped_after_the_first_span_leaves_nothing() {
	let scratch = Scratch::create("attached-write-stopped");
	let destination = scratch.join("file");
	let (asked, second) = (Cell::new(0), Notify::new());
	let read = |_, length| {
		asked.set(asked.get() + 1);
		let first = asked.get() == 1;
		let second = &second;
		async move {
			if !first {
				// The second span never arrives, as from a session gone
				// quiet, so only the stop ends this read.
				second.notify_one();
				std::future::pending::<()>().await;
			}
			Ok(vec![7; length])
		}
	};
	let written = write(&destination, CHUNK_BYTES + 1, read, second.notified()).await;
	assert!(matches!(written, Err(Error::Cancelled)), "{written:?}");
	assert_eq!(asked.get(), 2, "the stop ended the second read");
	let held: Vec<_> = std::fs::read_dir(&*scratch)
		.unwrap()
		.map(|entry| entry.unwrap().file_name())
		.collect();
	assert!(held.is_empty(), "{held:?}");
}

/// The sibling a write makes is a name [`under_way`] knows, and gives back
/// the name it wraps; a saved or merely hidden name is not.
#[test]
fn only_a_siblings_name_is_under_way() {
	let part = sibling(Path::new("/inbox/1/1-a.png")).unwrap();
	assert_eq!(under_way(part.file_name().unwrap()), Some("1-a.png"));
	for kept in ["1-a.png", ".hidden", ".a.part", ".a.x1.part", "..1.part"] {
		assert_eq!(under_way(std::ffi::OsStr::new(kept)), None, "{kept}");
	}
}
