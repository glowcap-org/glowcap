//! Save and release the operator link of a bot this person operates
//! (ADR-0078). One acquisition commits the held link and its row together.
//! The page reads a saved link back with `custodyRecipe` and follows it, so
//! nothing here dials the bot after the save.
use super::*;
use rooms_application::{
	agents::bot,
	live::following::Wanted,
	room::subject::{MAX_LINK, link_shaped},
};
use rooms_glowcap::client::Deadline;
use rooms_runtime::Error as RuntimeError;

#[wasm_bindgen]
impl RoomsManagedWorkspace {
	/// Check the pasted link once before preparing custody, even when a
	/// workspace conflict makes the page retry the acquisition. A read-only
	/// follow cannot operate the bot. Return the stop word or null on success.
	#[wasm_bindgen(js_name = checkBotLink)]
	pub fn check_bot_link(&self, link: js_sys::JsString) -> js_sys::Promise {
		let wanted = match scalar(link, MAX_LINK)
			.and_then(|link| Wanted::new(bot::KIND, &link, "brief").map_err(RuntimeError::invalid_by))
		{
			Ok(wanted) => wanted,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		self.driver.submit(wanted.link().len(), move |_| async move {
			let hold = workspace.live_following(&wanted).await.map_err(RuntimeError::from)?;
			let stopped = hold.probe().await.map_err(RuntimeError::from)?;
			Ok(stopped.map_or(JsValue::NULL, |reason| reason.word().into()))
		})
	}

	/// Hold `link`, a bot's operator link, under the row its text names
	/// (`Bot::id_for`). Answers `null` when the workspace already keeps that
	/// link, which also makes a retry after a committed save that lost its
	/// reply find nothing left to do.
	#[wasm_bindgen(js_name = prepareSaveBot)]
	pub fn prepare_save_bot(&self, link: js_sys::JsString) -> js_sys::Promise {
		let input = scalar(link, MAX_LINK).and_then(|link| {
			if !link_shaped(&link) {
				return Err(RuntimeError::invalid("An operator link is an ocapn:// sturdyref"));
			}
			let id = workspace::Bot::id_for(&link).map_err(RuntimeError::invalid)?;
			Ok((id, link))
		});
		let (id, link) = match input {
			Ok(input) => input,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(link.len(), move |environment| async move {
			let mut snapshot = workspace.snapshot().await.map_err(RuntimeError::from)?;
			if snapshot.intent.bots.as_slice().iter().any(|row| row.id == id) {
				return Ok(JsValue::NULL);
			}
			let reference = environment
				.platform
				.within(
					rooms_application::room::authority::REQUEST_TIMEOUT_MS,
					environment.enliven(&link),
				)
				.await
				.ok_or_else(|| RuntimeError::from(rooms_glowcap::client::Error::Timeout("Reaching the bot")))??;
			let mut platform = environment.platform.clone();
			let row = workspace::Bot {
				id,
				link: key(&mut platform)?,
			};
			let coordinate = row.coordinate();
			snapshot
				.intent
				.bots
				.try_push(row)
				.map_err(|_| RuntimeError::exhausted("This workspace keeps no more bots"))?;
			let imports = vec![Import {
				coordinate,
				reference,
				uri: Some(link),
			}];
			let acquisition = workspace
				.prepare_acquisition(snapshot.revision, imports, &[], &snapshot.intent)
				.map_err(RuntimeError::from)?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedAcquisition { driver, acquisition }.into())
		})
	}
	/// Release row `id`'s operator link and drop the row. Answers `null` when
	/// no row has that id, so a retry after a committed release that lost its
	/// reply finds nothing left to do.
	#[wasm_bindgen(js_name = prepareForgetBot)]
	pub fn prepare_forget_bot(&self, id: js_sys::JsString) -> js_sys::Promise {
		let id = match scalar(id, workspace::MAX_ID_UNITS) {
			Ok(id) => id,
			Err(error) => return rejected(error),
		};
		let workspace = self.workspace.clone();
		let driver = self.driver.clone();
		self.driver.submit(id.len(), move |_| async move {
			let mut snapshot = workspace.snapshot().await.map_err(RuntimeError::from)?;
			let rows = &mut snapshot.intent.bots;
			let Some(index) = rows
				.as_slice()
				.iter()
				.position(|row| row.id.text().as_str() == Some(&id))
			else {
				return Ok(JsValue::NULL);
			};
			let releases = [rows.remove(index).coordinate()];
			let acquisition = workspace
				.prepare_acquisition(snapshot.revision, Vec::new(), &releases, &snapshot.intent)
				.map_err(RuntimeError::from)?;
			let bytes = acquisition.retained_bytes();
			let acquisition = driver.hold(acquisition, bytes)?;
			Ok(RoomsManagedAcquisition { driver, acquisition }.into())
		})
	}
}
