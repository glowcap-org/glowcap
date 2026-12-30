// Direct line ownership, edits, files and recording preserve both peers’ exact sources.
export async function managedDirect(
	{
		binding,
		workspace,
		peerSession,
		peerObservation,
		directAccess,
		held,
		coordinate,
		peerCommand,
		peerNotice,
		peerMessage,
		message,
		notice,
		settle,
		bounded,
		archiveFilter,
	},
) {
	const peerDirect = (await peerSession.snapshot()).intent.conversations.find((row) => row.kind === "direct");
	if (!peerDirect) throw new Error("the counterpart did not retain its accepted direct conversation");
	const historyId = peerDirect.introduction == null
		? peerDirect.id
		: binding.directHistoryId(peerDirect.directory, peerDirect.introduction.registration);
	const directTyping = await workspace.typingSender(
		"direct",
		JSON.stringify(coordinate("directAccess", directAccess)),
	);
	held.push(directTyping);
	await directTyping.set(true);
	await peerNotice((event) =>
		event.target.id === peerDirect.id && event.notice.kind === "typing" && event.notice.on === true
	);
	await directTyping.set(false);
	await peerNotice((event) =>
		event.target.id === peerDirect.id && event.notice.kind === "typing" && event.notice.on === false
	);
	// A well-formed link with an unsupported transport stops as undialed.
	// Ill-formed follow requests are refused before starting a follow.
	const unsupported = "ocapn://abc.tcp-testing-only/s/nothing";
	for (
		const [kind, link, depth] of [["Bad Kind", unsupported, "brief"], ["transcript", "http://x/s/y", "brief"], [
			"transcript",
			unsupported,
			"deep",
		]]
	) {
		if (!await workspace.liveFollowing(kind, link, depth, [], false).then(() => false, () => true)) {
			throw new Error(`a follow of ${kind} ${link} ${depth} was not refused`);
		}
	}
	const follow = await workspace.liveFollowing("transcript", unsupported, "brief", [], false);
	const view = await bounded(follow.read(), "the follow of an unsupported transport did not answer");
	if (view == null || view.stopped !== "undialed" || view.copy != null) {
		throw new Error(`an unsupported transport did not stop as undialed without a copy: ${JSON.stringify(view)}`);
	}
	// The session owns the hold: it refuses a read after a release, and a second
	// release changes nothing.
	await follow.release();
	if (!await follow.read().then(() => false, () => true)) throw new Error("a released follow answered a read");
	await follow.release();
	// The line links a live object. Its links stay on it through an edit and a
	// refile, in each event and each archive, until it is withdrawn.
	const links = [["transcript", "ocapn://abc.tcp-testing-only/s/direct"]];
	const linked = (found) => JSON.stringify(found ?? []) === JSON.stringify(links);
	const peerPost = await peerCommand(
		"direct-post",
		"say",
		peerDirect.id,
		"A direct message through Loam",
		"[]",
		JSON.stringify(links),
	);
	const directLine = await message("A direct message through Loam");
	if (!linked(directLine.notice.links)) throw new Error("the direct line arrived without its links");
	if (!directLine.notice.marker || !peerPost.result.line || !peerPost.result.id) {
		throw new Error("the direct post did not return its sender identity and real line actor");
	}
	const authoredId = peerPost.result.id;
	const peerAfterPost = await peerSession.snapshot();
	if (
		!peerAfterPost.intent.conversations.find((row) => row.id === peerDirect.id).lines.some((line) =>
			line.id === authoredId
		)
	) {
		throw new Error("the sender did not commit its returned line custody");
	}
	if (!peerPost.result.history || peerPost.result.history.source === directLine.notice.history?.source) {
		throw new Error("the sender did not admit its independent recording coordinates");
	}
	const senderHistory = await peerSession.deviceHistory(true);
	held.push(senderHistory);
	async function senderArchived(text, state, files = 0) {
		return await bounded(
			(async () => {
				for (;;) {
					const page = await senderHistory.read(archiveFilter, "0", 100);
					const row = page.records.find(({ record }) =>
						record.source === peerPost.result.history.source &&
						record.generation === peerPost.result.history.generation &&
						record.id === peerPost.result.history.id
					)?.record;
					if (
						row?.text === text && row.state === state && row.attachments.length === files &&
						row.attachments.every((file) => file.blob != null)
					) {
						if (!row.mine || row.conversation !== historyId) {
							throw new Error(
								"outgoing recording lost its admitted sender or conversation",
							);
						}
						if (linked(row.links) !== (state !== "withdrawn")) {
							throw new Error("outgoing recording does not hold the line's links while it stands");
						}
						return row;
					}
					await new Promise((resolve) => setTimeout(resolve, 10));
				}
			})(),
			"sender archive commitment",
		);
	}
	await senderArchived("A direct message through Loam", "present");
	await peerCommand("direct-edit", "editLine", peerDirect.id, String(authoredId), "A direct edit through Loam");
	const directEdit = await message("A direct edit through Loam");
	if (directEdit.notice.marker.id !== directLine.notice.marker.id || directEdit.notice.marker.change !== "edited") {
		throw new Error("direct edit lost its line identity");
	}
	if (
		!directLine.notice.history ||
		JSON.stringify(directEdit.notice.history) !== JSON.stringify(directLine.notice.history)
	) {
		throw new Error("direct edit lost its original archive coordinates");
	}
	if (!linked(directEdit.notice.links)) throw new Error("a direct edit took the line's links");
	await senderArchived("A direct edit through Loam", "edited");
	const receiverHistory = await workspace.deviceHistory(false);
	held.push(receiverHistory);
	await bounded(
		(async () => {
			for (;;) {
				const page = await receiverHistory.read(archiveFilter, "0", 100);
				const row = page.records.find(({ record }) =>
					record.kind === "line" && record.text === "A direct edit through Loam"
				)?.record;
				if (row) {
					if (!linked(row.links)) throw new Error("the receiver's recording lost the line's links");
					return;
				}
				await new Promise((resolve) => setTimeout(resolve, 10));
			}
		})(),
		"receiver archive commitment",
	);
	const sentBytes = new TextEncoder().encode("Exact outgoing direct bytes");
	const refile = await peerSession.prepareUpload(
		"sender-refile",
		(await peerSession.snapshot()).revision,
		peerDirect.id,
		"A direct refile through Loam",
		"[]",
		[
			new binding.RoomsBrowserSource(
				"sender.txt",
				"text/plain",
				sentBytes.length,
				0,
				0,
				(offset, length) => Promise.resolve(sentBytes.slice(offset, offset + length)),
			),
		],
		String(authoredId),
		new Uint32Array(),
	);
	held.push(refile);
	let senderCursor = (await peerObservation.poll()).cursor;
	if ((await refile.submit()).status === "conflict") throw new Error("the direct refile conflicted before admission");
	for (;;) {
		const status = await refile.status();
		if (status === "committed") break;
		if (status !== "pending") throw new Error(`direct refile receipt: ${status}`);
		senderCursor = (await peerObservation.receive(senderCursor)).cursor;
	}
	if (!linked((await message("A direct refile through Loam")).notice.links)) {
		throw new Error("a direct refile took the line's links");
	}
	const sentRecord = await senderArchived("A direct refile through Loam", "refiled", 1);
	const sentBlob = await senderHistory.attachment(JSON.stringify(sentRecord), 0);
	held.push(sentBlob);
	if (new TextDecoder().decode(await sentBlob.read("0", sentBytes.length)) !== new TextDecoder().decode(sentBytes)) {
		throw new Error("the sender archive did not capture the exact source bytes");
	}
	await peerCommand("direct-withdraw", "withdrawLine", peerDirect.id, String(authoredId));
	const directWithdrawal = await notice((event) =>
		event.target.kind === "direct" && event.notice.marker?.id === directLine.notice.marker.id &&
		event.notice.marker?.change === "withdrawn"
	);
	if (JSON.stringify(directWithdrawal.notice.history) !== JSON.stringify(directLine.notice.history)) {
		throw new Error("direct withdrawal lost its original archive coordinates");
	}
	if (directWithdrawal.notice.links.length !== 0) throw new Error("a withdrawn direct line kept its links");
	await senderArchived("", "withdrawn");
	const directReply = await workspace.prepareCommand("direct-reply", (await workspace.snapshot()).revision, "say", [
		"direct",
		"Reply through the saved direct route",
	]);
	held.push(directReply);
	await settle(directReply);
	await peerMessage("Reply through the saved direct route");
	return directTyping;
}
