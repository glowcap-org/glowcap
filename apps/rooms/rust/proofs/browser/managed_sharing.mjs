// Two actual application Hosts share exact issued use and control through the
// production Noise relay. Descriptive grant IDs never reconstruct authority.

export async function managedSharing({ moduleUrl = "/rooms_contract_proofs.js" } = {}) {
	const binding = await import(moduleUrl);
	await binding.default();
	const first = new binding.RoomsManagedApplication(
		crypto.randomUUID(),
		false,
		() => {},
		undefined,
		new URL(".", document.baseURI).href,
	);
	const receiverTab = crypto.randomUUID();
	let second = new binding.RoomsManagedApplication(
		receiverTab,
		false,
		() => {},
		undefined,
		new URL(".", document.baseURI).href,
	);
	const held = [];
	let failure;
	// A management request commits, or the proof stops on the outcome it read.
	async function committed(request, what) {
		const outcome = await request.submitOutcome();
		if (outcome.status !== "committed") throw new Error(`${what} did not commit: ${JSON.stringify(outcome)}`);
		return outcome;
	}
	async function lifecycle(control, verb, revision) {
		const method = { pause: "preparePause", resume: "prepareResume", revoke: "prepareRevoke" }[verb];
		const request = await control[method](revision);
		held.push(request);
		await committed(request, verb);
		return request;
	}

	try {
		const root = await first.management();
		held.push(root);
		const permissions = ["observeWorkspace"];
		const powers = {
			inspect: true,
			pause: true,
			resume: true,
			revoke: true,
			delegateControl: false,
			editCeiling: permissions,
			issueCeiling: null,
		};
		const request = await root.prepareIssue(
			(await root.inspect()).revision,
			JSON.stringify({ ceiling: permissions, configured: permissions }),
			"Shared observer",
			false,
			0,
			JSON.stringify(powers),
		);
		held.push(request);
		const { access: use, control } = await committed(request, "issuance");
		held.push(use, control);
		const useLink = await use.publish();
		const controlLink = await control.publish();
		const ownUse = await first.workspace();
		held.push(ownUse);
		for (const own of [ownUse, root]) {
			const refusal = await own.publish().then(() => null, (error) => error);
			if (refusal?.reason !== "RetiredPublication") {
				throw new Error(`the browser published its own unrevocable link: ${JSON.stringify(refusal)}`);
			}
		}
		const managing = await root.prepareIssue(
			(await root.inspect()).revision,
			JSON.stringify({ ceiling: permissions, configured: permissions }),
			"Shared manager",
			false,
			0,
			JSON.stringify({ ...powers, delegateControl: true, issueCeiling: permissions }),
		);
		held.push(managing);
		const manager = await committed(managing, "manager issuance");
		held.push(manager.access, manager.control);
		const managerLink = await manager.control.publish();
		if (new Set([useLink, controlLink, managerLink]).size !== 3) {
			throw new Error("issued publication substituted a use endpoint or another control");
		}
		if (await control.publish() !== controlLink || await use.publish() !== useLink) {
			throw new Error("sharing reissued the held branch");
		}
		let remoteUse = await second.attachWorkspace(useLink);
		let remoteControl = await second.attachControl(controlLink);
		held.push(remoteUse, remoteControl);
		await remoteUse.snapshot();
		if ((await remoteControl.inspect()).label !== "Shared observer") {
			throw new Error("shared control attached to another grant");
		}
		if (await remoteUse.publish() !== useLink || await remoteControl.publish() !== controlLink) {
			throw new Error("foreign capability lost its original publication home");
		}
		const localCustody = await second.workspace();
		held.push(localCustody);
		const savingForeign = await localCustody.prepareSaveAccess("foreign", remoteUse, remoteControl);
		held.push(savingForeign);
		await savingForeign.submit();
		await savingForeign.submit();
		const restoredUse = await second.savedWorkspace("foreign");
		const restoredControl = await second.savedControl("foreign");
		held.push(restoredUse, restoredControl);
		await restoredUse.snapshot();
		if ((await restoredControl.inspect()).label !== "Shared observer") {
			throw new Error("saved foreign control changed its exact target");
		}
		if (await restoredUse.publish() !== useLink || await restoredControl.publish() !== controlLink) {
			throw new Error("restored foreign capability lost its canonical publication home");
		}
		// A real session link resolves, but the Add bot check must reject it.
		const botLink = useLink;
		if (await localCustody.checkBotLink(botLink) == null || (await localCustody.snapshot()).intent.bots != null) {
			throw new Error("a session link passed as a bot or changed custody");
		}
		// Independently exercise storage with this durable reference. Custody
		// preserves the exact link across relaunch without operating its target.
		const saveBot = await localCustody.prepareSaveBot(botLink);
		held.push(saveBot);
		const savedBot = await saveBot.submit();
		if (savedBot.status !== "committed") throw new Error(`bot save did not commit: ${JSON.stringify(savedBot)}`);
		if (await localCustody.prepareSaveBot(botLink) !== null) throw new Error("a kept bot link saved twice");
		await second.close();
		second.free();
		second = new binding.RoomsManagedApplication(
			receiverTab,
			true,
			() => {},
			undefined,
			new URL(".", document.baseURI).href,
		);
		remoteUse = await second.savedWorkspace("foreign");
		remoteControl = await second.savedControl("foreign");
		held.push(remoteUse, remoteControl);
		await remoteUse.snapshot();
		if (
			await remoteUse.publish() !== useLink || await remoteControl.publish() !== controlLink ||
			(await remoteControl.inspect()).label !== "Shared observer"
		) {
			throw new Error("cold foreign restoration changed authority or publication home");
		}
		// The kept bot link reads back exactly on cold launch, and forgetting it
		// releases the held link with its row.
		const keeping = await second.workspace();
		held.push(keeping);
		const bots = (await keeping.snapshot()).intent.bots;
		const botAt = JSON.stringify({ role: "botOperator", key: bots?.[0]?.link });
		if (bots?.length !== 1 || await keeping.custodyRecipe(botAt) !== botLink) {
			throw new Error("a kept bot link did not read back exactly on cold launch");
		}
		const forgetBot = await keeping.prepareForgetBot(bots[0].id);
		held.push(forgetBot);
		const forgotten = await forgetBot.submit();
		if (forgotten.status !== "committed") {
			throw new Error(`bot forget did not commit: ${JSON.stringify(forgotten)}`);
		}
		if (await keeping.prepareForgetBot(bots[0].id) !== null) throw new Error("a forgotten bot row released twice");
		if ((await keeping.snapshot()).intent.bots != null) throw new Error("a forgotten bot row stayed");
		let unread = false;
		try {
			await keeping.custodyRecipe(botAt);
		} catch {
			unread = true;
		}
		if (!unread) throw new Error("a forgotten bot link still reads back");
		// A broken link is replaced: relink closes the stale session, dials the
		// saved access again, and the new workspace answers as the old one did.
		const redialed = await second.relink("foreign", remoteUse);
		held.push(redialed);
		await redialed.snapshot();
		if (await redialed.publish() !== useLink) throw new Error("relink lost the saved publication home");
		let staleAnswered = true;
		try {
			await remoteUse.snapshot();
		} catch {
			staleAnswered = false;
		}
		if (staleAnswered) throw new Error("relink left the stale session answering");
		remoteUse = redialed;
		remoteControl = await second.savedControl("foreign");
		held.push(remoteControl);
		const inspection = {
			inspect: true,
			pause: false,
			resume: false,
			revoke: false,
			delegateControl: false,
			editCeiling: null,
			issueCeiling: null,
		};
		const narrowing = await manager.control.prepareAttenuation(JSON.stringify(inspection));
		held.push(narrowing);
		const narrow = await narrowing.submit();
		held.push(narrow);
		const narrowLink = await narrow.publish();
		if (narrowLink === managerLink) throw new Error("control sharing widened an attenuated branch");
		const remoteNarrow = await second.attachControl(narrowLink);
		held.push(remoteNarrow);
		const narrowState = await remoteNarrow.describe();
		if (!narrowState.inspect || narrowState.pause || narrowState.delegateControl) {
			throw new Error("shared attenuated control changed its powers");
		}
		const remoteManager = await second.attachControl(managerLink);
		held.push(remoteManager);
		const foreignNarrowing = await remoteManager.prepareAttenuation(JSON.stringify(inspection));
		held.push(foreignNarrowing);
		const foreignNarrow = await foreignNarrowing.submit();
		held.push(foreignNarrow);
		const foreignNarrowLink = await foreignNarrow.publish();
		if (new URL(foreignNarrowLink).host !== new URL(managerLink).host || foreignNarrowLink === managerLink) {
			throw new Error("foreign derivation lost its publication owner or widened its endpoint");
		}
		const foreignIssuing = await remoteManager.prepareIssue(
			(await remoteManager.inspect()).revision,
			JSON.stringify({ ceiling: permissions, configured: permissions }),
			"Issued through remote management",
			false,
			0,
			JSON.stringify(powers),
		);
		held.push(foreignIssuing);
		const foreignIssued = await committed(foreignIssuing, "foreign issuance");
		held.push(foreignIssued.access, foreignIssued.control);
		const foreignIssuedLink = await foreignIssued.access.publish();
		const foreignIssuedControlLink = await foreignIssued.control.publish();
		if (
			new URL(foreignIssuedLink).host !== new URL(managerLink).host ||
			new URL(foreignIssuedControlLink).host !== new URL(managerLink).host
		) {
			throw new Error("foreign issuance published at the receiving Host");
		}
		const checkForeignIssued = await second.attachControl(foreignIssuedControlLink);
		held.push(checkForeignIssued);
		if ((await checkForeignIssued.inspect()).label !== "Issued through remote management") {
			throw new Error("foreign issuance changed its target");
		}
		const ownIssued = await first.attachControl(foreignIssuedControlLink);
		held.push(ownIssued);
		if ((await ownIssued.inspect()).label !== "Issued through remote management") {
			throw new Error("own-Host fetch changed the foreign-issued target");
		}
		let refused = false;
		try {
			await lifecycle(remoteNarrow, "pause", (await remoteNarrow.inspect()).revision);
		} catch {
			refused = true;
		}
		if (!refused) throw new Error("shared inspector paused its target");
		const pause = await lifecycle(control, "pause", (await control.inspect()).revision);
		const paused = await remoteControl.inspect();
		if (paused.status !== "paused") throw new Error("shared control lost the pause");
		await committed(pause, "pause replay");
		if ((await control.inspect()).revision !== paused.revision) throw new Error("pause replay changed revision");
		refused = false;
		try {
			await remoteUse.snapshot();
		} catch {
			refused = true;
		}
		if (!refused) throw new Error("shared use ignored the pause");
		const resume = await lifecycle(remoteControl, "resume", paused.revision);
		const resumed = await remoteControl.inspect();
		await committed(resume, "resume replay");
		await committed(pause, "old pause replay");
		if ((await control.inspect()).revision !== resumed.revision || (await control.inspect()).status !== "active") {
			throw new Error("old lifecycle replay invoked the target again");
		}
		const stale = await control.preparePause(paused.revision);
		held.push(stale);
		const staleOutcome = await stale.submitOutcome();
		if (staleOutcome.status === "committed" || staleOutcome.status === "uncertain") {
			throw new Error(`fresh lifecycle ignored its expected revision: ${JSON.stringify(staleOutcome)}`);
		}
		await use.snapshot();
		await remoteUse.snapshot();
		const revoke = await lifecycle(control, "revoke", (await control.inspect()).revision);
		await committed(revoke, "revoke replay");
		refused = false;
		try {
			await remoteUse.snapshot();
		} catch {
			refused = true;
		}
		if (!refused || (await remoteControl.describe()).available) {
			throw new Error("shared capabilities survived revocation");
		}
		// A page whose access was revoked dials again and is told so, at the dial
		// or at the first read through it. The answer is the session's refusal,
		// never `session-unreachable`, which a page retries.
		let redial = null;
		try {
			const again = await second.relink("foreign", remoteUse);
			held.push(again);
			await again.snapshot();
		} catch (error) {
			redial = error;
		}
		if (redial == null) throw new Error("a revoked access dialed again and read the session");
		if (redial.code === "session-unreachable") {
			throw new Error(`a revoked access was reported as an unreachable session: ${redial.code}`);
		}
	} catch (error) {
		failure = error;
	} finally {
		for (const handle of held.reverse()) handle.free();
		const results = await Promise.allSettled([second.close(), first.close()]);
		second.free();
		first.free();
		const failed = results.find((result) => result.status === "rejected");
		if (failed) {
			failure = failure
				? new AggregateError([failure, failed.reason], "Sharing and cleanup failed")
				: failed.reason;
		}
	}
	if (failure) throw failure;
}
