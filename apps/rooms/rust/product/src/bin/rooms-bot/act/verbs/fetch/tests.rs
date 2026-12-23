use super::*;
use crate::bot::{classify::Seq, rooms::Cursor};

fn line(id: &str, indexes: &[usize]) -> ContextLine {
	ContextLine {
		ambient: true,
		seq: Seq(1),
		event: Cursor::new(format!("event-{id}")).unwrap(),
		line: id.into(),
		from: Some("ann".into()),
		text: "see this".into(),
		files: indexes
			.iter()
			.map(|index| Attachment {
				token: format!("token-{id}"),
				index: *index,
				name: format!("{id}-{index}.txt"),
				mime: "text/plain".into(),
				size: 1,
				width: 0,
				height: 0,
			})
			.collect(),
	}
}

/// The name of the file `flags` choose among the lines a ring holds, or the
/// refusal.
fn choose(flags: &[(&str, &str)]) -> Result<String, String> {
	let mut request = Request::tool("fetch");
	for (flag, value) in flags {
		request.named.insert((*flag).into(), vec![(*value).into()]);
	}
	let earlier = [line("", &[0]), line("7", &[3]), line("8", &[0, 1]), line("9", &[])];
	chosen(&request, &earlier)
		.map(|file| file.name.clone())
		.map_err(|error| error.to_string())
}

#[test]
fn a_line_and_an_index_choose_one_file() {
	assert_eq!(choose(&[("line", "7")]).unwrap(), "7-3.txt");
	assert_eq!(choose(&[("line", "7"), ("index", "3")]).unwrap(), "7-3.txt");
	assert_eq!(choose(&[("line", "8"), ("index", "1")]).unwrap(), "8-1.txt");
}

#[test]
fn a_request_that_names_no_line_is_refused() {
	for flags in [&[][..], &[("line", "")], &[("index", "0")]] {
		assert_eq!(choose(flags).unwrap_err(), "--line is required", "{flags:?}");
	}
}

#[test]
fn a_line_that_is_not_kept_or_has_no_files_is_refused_with_what_to_use() {
	for id in ["6", " 7", "07", "9"] {
		let refused = choose(&[("line", id)]).unwrap_err();
		assert!(refused.contains(&format!("{id:?}")), "{refused}");
		assert!(refused.contains("Use a `line` and `index`"), "{refused}");
	}
}

#[test]
fn several_files_need_an_index_and_the_refusal_names_each() {
	let refused = choose(&[("line", "8")]).unwrap_err();
	assert!(
		refused.contains("--index is required") && refused.ends_with("index 0, 1"),
		"{refused}"
	);
}

#[test]
fn an_index_no_file_has_is_refused_with_the_ones_there_are() {
	for index in ["0", "4", "03", "+3", "x", ""] {
		let refused = choose(&[("line", "7"), ("index", index)]).unwrap_err();
		assert!(refused.contains(&format!("no file with index {index:?}")), "{refused}");
		assert!(refused.contains("have index 3."), "{refused}");
	}
}

#[test]
fn a_failed_fetch_names_its_cause_and_the_remedy() {
	let access = failure::fetch(&ViewError::CannotOpenFiles).to_string();
	assert!(access.contains("--allow=readFile"), "{access}");
	let late = failure::fetch(&ViewError::Cancelled).to_string();
	assert!(
		late.contains("time ran out") && late.contains("nothing was saved"),
		"{late}"
	);
}
