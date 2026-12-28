//! Cutting an inventory to a page. A page is a few dozen rows whether the
//! directory holds thirty or three hundred thousand, so the search and the
//! count happen here, once, over every already-built row.
use alloc::{string::String, vec::Vec};

/// Where a row stands in its list: `order` is what the list is sorted by,
/// and `id` tells apart two rows that sort alike. No two rows of one list
/// share a key, and a row keeps its key while what it sorts by stays the
/// same, so a key names a place in the list whether or not its row is still
/// there.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Key {
	order: String,
	id: String,
}

/// The most of what a list is sorted by that a key holds. Rows alike this
/// far are told apart by `id` alone.
const MAX_ORDER_BYTES: usize = 512;

/// The longest cursor an ask may carry, in UTF-16 units as every admitted
/// text is counted.
pub const MAX_CURSOR: usize = 8192;

/// Whether `cursor` is short enough to ask with. An empty one asks for the
/// first page.
pub fn fits(cursor: &str) -> bool {
	cursor.encode_utf16().take(MAX_CURSOR + 1).count() <= MAX_CURSOR
}

impl Key {
	/// `id` is the row's own bounded name. `order` is kept up to its bound,
	/// so a cursor stays one an ask can carry however long a shown name is.
	pub fn new(order: &str, id: &str) -> Self {
		Self {
			order: order
				.char_indices()
				.take_while(|(at, c)| at + c.len_utf8() <= MAX_ORDER_BYTES)
				.map(|(_, c)| c)
				.collect(),
			id: id.into(),
		}
	}
	/// The key as the one text a page answers and the next ask hands back.
	/// A holder returns it as given and reads nothing in it.
	pub fn cursor(&self) -> String {
		alloc::format!("{}:{}{}", self.order.len(), self.order, self.id)
	}
	/// The key `cursor` names, when it is exactly what `cursor()` writes for
	/// a key. It may come from another list or another server: a key names a
	/// place in whatever list it is asked of.
	pub fn read(cursor: &str) -> Option<Self> {
		if !fits(cursor) {
			return None;
		}
		let (len, rest) = cursor.split_once(':')?;
		let len = len.parse().ok().filter(|len| *len <= MAX_ORDER_BYTES)?;
		let key = Self {
			order: rest.get(..len)?.into(),
			id: rest.get(len..)?.into(),
		};
		(key.cursor() == cursor).then_some(key)
	}
}

/// A number as an `order` that sorts as the number does.
pub fn ordinal(number: u64) -> String {
	alloc::format!("{number:020}")
}

/// One candidate row: its place in the list, its lowercased search text, the
/// row itself, and the act that retires it, when one exists.
pub struct Source<T, A> {
	pub key: Key,
	pub text: String,
	pub row: T,
	pub retire: Option<A>,
}

/// The search words, lowercased: every one must be a substring of a row's
/// text, in any order, in any field.
pub fn words(query: &str) -> Vec<String> {
	query
		.trim()
		.to_lowercase()
		.split_whitespace()
		.map(String::from)
		.collect()
}

pub fn matches(text: &str, words: &[String]) -> bool {
	words.iter().all(|word| text.contains(word.as_str()))
}

/// Prematched search text from the fields a row is found by.
pub fn search_text(parts: &[&str]) -> String {
	let mut text = String::new();
	for part in parts.iter().filter(|part| !part.is_empty()) {
		if !text.is_empty() {
			text.push(' ');
		}
		text.push_str(part);
	}
	text.to_lowercase()
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Page<T> {
	pub rows: Vec<T>,
	/// The key of the last row sent, when the match ran past this page. The
	/// next page is asked for after it.
	pub next: Option<Key>,
	/// Every match, not only what was sent.
	pub total: u64,
}

/// The first `limit` rows after `after` among those matching `query`, in key
/// order. A page is cut by key and not by count, so the pages of a list join
/// while rows come and go between them: no key is sent twice, and a row is
/// missed only if its key came to sort behind the cursor after that page was
/// read. A new row can, and so can one renamed or moved to an earlier kind.
pub fn query_page<T, A>(
	sources: impl Iterator<Item = Source<T, A>>,
	query: &str,
	after: Option<&Key>,
	limit: u64,
) -> Page<T> {
	let words = words(query);
	let limit = usize::try_from(limit).unwrap_or(usize::MAX);
	let mut rest = Vec::new();
	let mut total = 0u64;
	for source in sources {
		if !matches(&source.text, &words) {
			continue;
		}
		total += 1;
		if after.is_none_or(|after| source.key > *after) {
			rest.push((source.key, source.row));
		}
	}
	let more = rest.len() > limit;
	if more {
		rest.select_nth_unstable_by(limit, |a, b| a.0.cmp(&b.0));
		rest.truncate(limit);
	}
	rest.sort_unstable_by(|a, b| a.0.cmp(&b.0));
	Page {
		next: if more {
			rest.last().map(|(key, _)| key.clone())
		} else {
			None
		},
		rows: rest.into_iter().map(|(_, row)| row).collect(),
		total,
	}
}

/// The first `limit` matching acts and the count of all matching acts.
pub fn query_batch<T, A>(sources: impl Iterator<Item = Source<T, A>>, query: &str, limit: u64) -> (Vec<A>, u64) {
	let words = words(query);
	let mut acts = Vec::new();
	let mut eligible = 0u64;
	for source in sources {
		let Some(act) = source.retire else { continue };
		if !matches(&source.text, &words) {
			continue;
		}
		eligible += 1;
		if (acts.len() as u64) < limit {
			acts.push(act);
		}
	}
	(acts, eligible)
}

#[cfg(test)]
mod tests {
	use super::*;
	use alloc::vec;

	fn sources() -> Vec<Source<u32, u32>> {
		(0..40)
			.map(|n| Source {
				key: key(u64::from(n)),
				text: search_text(&[&alloc::format!("room-{n}"), if n % 2 == 0 { "sweep" } else { "keep" }]),
				row: n,
				retire: Some(n),
			})
			.collect()
	}

	fn key(n: u64) -> Key {
		Key::new(&ordinal(n), "")
	}

	#[test]
	fn a_page_counts_every_match_and_sends_one_page() {
		let page = query_page(sources().into_iter(), "sweep", None, 5);
		assert_eq!(page.rows, vec![0, 2, 4, 6, 8]);
		assert_eq!(page.next, Some(key(8)));
		assert_eq!(page.total, 20);
		let last = query_page(sources().into_iter(), "sweep", Some(&key(28)), 32);
		assert_eq!(last.rows, vec![30, 32, 34, 36, 38]);
		assert_eq!(last.next, None);
		assert_eq!(last.total, 20);
		let exact = query_page(sources().into_iter(), "sweep", Some(&key(28)), 5);
		assert_eq!(exact.next, None, "a page that ends the list names no next one");
		let two_words = query_page(sources().into_iter(), "Sweep room-1", None, 32);
		assert_eq!(two_words.total, 5, "the even rooms among room-1x");
		let (acts, total) = query_batch(sources().into_iter(), "keep", 3);
		assert_eq!(acts, vec![1, 3, 5]);
		assert_eq!(total, 20);
	}

	#[test]
	fn a_cursor_reads_back_as_its_key_and_refuses_what_is_not_one() {
		for (order, id) in [("", ""), ("0général", "a:b"), ("12:", ":")] {
			let key = Key::new(order, id);
			assert_eq!(Key::read(&key.cursor()), Some(key));
		}
		let long = Key::new(&"é".repeat(MAX_ORDER_BYTES), "id");
		assert_eq!(long.order.len(), MAX_ORDER_BYTES);
		assert_eq!(Key::read(&long.cursor()), Some(long));
		let wide = alloc::format!("{}:{}", MAX_ORDER_BYTES + 1, "a".repeat(MAX_ORDER_BYTES + 1));
		for bad in ["", "abc", "3:ab", "x:abc", "1:é", "-1:a", "+3:abc", "03:abc", &wide] {
			assert_eq!(Key::read(bad), None, "{bad}");
		}
		let long = alloc::format!("0:{}", "a".repeat(MAX_CURSOR));
		assert_eq!(Key::read(&long), None);
	}

	#[test]
	fn pages_are_cut_in_key_order_whatever_order_the_rows_arrive_in() {
		let page = query_page(sources().into_iter().rev(), "", Some(&key(3)), 3);
		assert_eq!(page.rows, vec![4, 5, 6]);
		assert_eq!(page.next, Some(key(6)));
	}

	#[test]
	fn pages_join_while_rows_come_and_go_between_them() {
		let first = query_page(sources().into_iter(), "", None, 4);
		assert_eq!(first.rows, vec![0, 1, 2, 3]);
		// The cursor's own row and one before it leave, and one arrives ahead.
		let moved = || {
			sources()
				.into_iter()
				.filter(|source| source.row != 3 && source.row != 1)
				.chain(core::iter::once(Source {
					key: Key::new(&ordinal(4), "new"),
					text: String::new(),
					row: 99,
					retire: None,
				}))
		};
		let second = query_page(moved(), "", first.next.as_ref(), 3);
		assert_eq!(
			second.rows,
			vec![4, 99, 5],
			"the page starts after the place the cursor names"
		);
		assert_eq!(second.total, 39);
	}

	#[test]
	fn a_sweep_counts_only_matches_it_can_retire() {
		let candidates = || {
			sources().into_iter().take(4).map(|mut source| {
				if source.row == 0 {
					source.retire = None;
				}
				source
			})
		};
		assert_eq!(query_page(candidates(), "sweep", None, 4).total, 2);
		assert_eq!(query_batch(candidates(), "sweep", 1), (vec![2], 1));
		assert_eq!(query_batch(candidates(), "sweep", 0), (vec![], 1));
	}
}
