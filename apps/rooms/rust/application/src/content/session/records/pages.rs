//! Versioned, ordered payload fragments. The owning graph retains every part.
use super::{Error, MAX_PAGES, PAGE_BYTES};
use alloc::{borrow::Cow, vec::Vec};

pub(super) const HEADER: usize = 14;
pub(super) const BODY: usize = PAGE_BYTES - HEADER;
pub(super) fn fragment_count(schema: u64, payload: &[u8]) -> Result<usize, Error> {
	if payload.len() < HEADER || payload[..8] != schema.to_be_bytes() {
		return Err(Error::Format);
	}
	let count = usize::from(u16::from_be_bytes([payload[12], payload[13]]));
	if count == 0 || count > MAX_PAGES {
		return Err(Error::Format);
	}
	Ok(count)
}
pub fn encode(schema: u64, bytes: &[u8]) -> Result<Vec<Vec<u8>>, Error> {
	if bytes.len() > super::custody::MAX_AUTHORITY_BYTES {
		return Err(Error::Capacity);
	}
	let count = bytes.len().div_ceil(BODY).max(1);
	if count > MAX_PAGES {
		return Err(Error::Capacity);
	}
	let mut pages = Vec::with_capacity(count);
	for index in 0..count {
		let body = &bytes[(index * BODY).min(bytes.len())..((index + 1) * BODY).min(bytes.len())];
		let mut page = Vec::with_capacity(HEADER + body.len());
		page.extend_from_slice(&schema.to_be_bytes());
		page.extend_from_slice(&super::super::VERSION.to_be_bytes());
		page.extend_from_slice(&(index as u16).to_be_bytes());
		page.extend_from_slice(&(count as u16).to_be_bytes());
		page.extend_from_slice(body);
		pages.push(page);
	}
	Ok(pages)
}
/// Borrow a complete record directly from Loam. Only a fragmented record
/// needs contiguous storage, after every fragment has passed validation.
pub fn decode(schema: u64, payloads: &[impl AsRef<[u8]>]) -> Result<Cow<'_, [u8]>, Error> {
	if payloads.is_empty() || payloads.len() > MAX_PAGES {
		return Err(Error::Capacity);
	}
	super::check_budget(payloads.iter().map(AsRef::as_ref))?;
	let mut length = 0;
	for (index, page) in payloads.iter().map(AsRef::as_ref).enumerate() {
		if page.len() < HEADER
			|| page[..8] != schema.to_be_bytes()
			|| page[8..10] != super::super::VERSION.to_be_bytes()
			|| page[10..12] != (index as u16).to_be_bytes()
			|| page[12..14] != (payloads.len() as u16).to_be_bytes()
		{
			return Err(Error::Format);
		}
		if index + 1 != payloads.len() && page.len() != PAGE_BYTES {
			return Err(Error::Format);
		}
		length += page.len() - HEADER;
	}
	if let [page] = payloads {
		return Ok(Cow::Borrowed(&page.as_ref()[HEADER..]));
	}
	let mut bytes = Vec::with_capacity(length);
	for page in payloads {
		bytes.extend_from_slice(&page.as_ref()[HEADER..]);
	}
	Ok(Cow::Owned(bytes))
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn only_fragmented_records_need_a_copy_and_every_header_is_checked() {
		for length in [0, 1, BODY, BODY + 1, 2 * BODY, 2 * BODY + 1] {
			let body: Vec<_> = (0..length).map(|i| i as u8).collect();
			let mut pages = encode(7, &body).unwrap();
			let read = |pages: &[Vec<u8>]| {
				let decoded = decode(7, pages)?;
				assert_eq!(decoded.as_ref(), body);
				assert_eq!(matches!(decoded, Cow::Borrowed(_)), length <= BODY);
				Ok::<_, Error>(())
			};
			read(&pages).unwrap();
			for index in 0..pages.len() {
				for byte in 0..HEADER {
					pages[index][byte] ^= 1;
					assert!(matches!(read(&pages), Err(Error::Format)));
					pages[index][byte] ^= 1;
				}
			}
		}
	}
}
