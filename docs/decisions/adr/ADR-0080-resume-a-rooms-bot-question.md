---
id: ADR-0080
status: proposed
date: 2026-12-06
tags: ["rooms", "capabilities", "agents", "presence"]
decision: "A private capability can resume one pending direct turn, and the bot owns the deadline for its question."
supersedes: []
superseded_by: []
amends: []
amended_by: []
---

# ADR-0080 Resume a Rooms bot question

## Context

A browser reload retires its live DM route. An old turn stays visible, but the
new route has a different registration and inbox. The bot refuses an action
from that route under [ADR-0079](ADR-0079-thread-lines.md). Rooms can recognize a returning room asker once the
new connection proves the same room author. The bot still waits on its usual
question timer even when that asker has gone away.

## Decision

### Continue one direct turn

At the first answerable question of a direct turn, the bot's workspace gives the original asker
a private continuation through the exact reciprocal route that carried the
prompt. The continuation names the turn and its original posting grant. The
asking workspace keeps it in that grant's private custody. For an attached
reader, the hosted workspace owns that custody. Transcript watches, archives,
exports and Rooms diagnostics carry no continuation. A raw CapTP frame trace
belongs to the process operator and has the same trust boundary as wire access.

To continue, the asking workspace uses the new reciprocal DM route to the
same directory and peer registration. The bot's workspace checks the
installed inbox and the connection that delivered the request. It forwards
the request to the bot process that issued the continuation and supplies the
destination from the admitted route. Possession of the continuation
authorizes the transfer. Before sending, the asking workspace saves its
attempt number and successor secret in private custody.

The first eligible commit binds the replacement, activates the saved successor
and removes the previous route's Answer and Stop authority in one operation.
The runner checks that the exact question still waits before it changes
the route. An Answer claims that question when it enters the existing queue
and is acknowledged after the agent's input writer accepts it. Redeem cannot
move a claimed question or a stopped turn.
An exact retry can recover the result through the same authorized inbox while
the turn remains pending. If the reply is lost and that inbox closes, the
asking workspace already holds the successor, which can authorize another
replacement. On the next authenticated route, the issuer confirms the exact
commit or fences the staged attempt before the workspace reuses its
predecessor. A per-generation attempt counter lets that fence reject delayed
copies with one stored upper bound. The issuer shares only the pending turn's
watch through the verified route.

The replacement may answer or stop the pending turn and receive its final
reply under the original posting grant. The bot records the new reply route
before acknowledging a transfer. Final delivery posts a new line there.
The bot keeps its original turn and work directory. Other private work,
including files and reminders, stays with its original posting grant.
Settling the question retires redemption. The admitted replacement can
reopen the live turn on its exact route while the runner works and its saved
watch is retained. Explicit close removes the watch and revokes a
continuation bound to that conversation or staged to move into it. Completion,
expiry and owner loss also retire the continuation. When the live runner ends
before saving a reply, the bot sends an interruption notice
to the saved replacement route if that exact route still accepts posts. This
also applies after a bot restart. Reopening a nickname carries no prior authority.

### Wait for the original asker

The bot runner starts a five-minute deadline when the question opens. Once it
learns that the last authenticated connection for the original asker ended,
it starts a 60-second grace period. A verified return before grace expires
clears that period. A later departure starts another period, and the original
five-minute deadline always applies. The runner's monotonic clock makes expiry
win against Answer and Redeem at the deadline. It declines the question once
through the normal path so queued work can proceed. The turn's Stop control
can still stop any remaining work.

Presence follows the posting authority used by the original prompt. Its owner
must be able to count the original participant's authenticated connections.
Subscribe with an initial snapshot and ordered transitions to and from zero.
Share the observation across pending questions for the same participant.
One connection ending can start grace only if the owner knows it was the last.
A DM return must redeem its continuation to regain authority over the question.
Grace is available for room seats. Direct questions use the original deadline
until the workspace can prove the asker’s presence. With unknown presence,
the original deadline governs. A missed transition leaves
presence unknown until a new authoritative snapshot. The bot reacts to
connection transitions without polling the roster.

A hosted workspace can keep its connections to other Rooms peers after every
browser disconnects. Shortening the wait there requires a participant-scoped
attachment grant and observation by the workspace that admits it. Until that
signal exists, its attachment presence is unknown. Operator approvals still
belong to the operator and use the current five-minute wait. During grace the
turn shows that it is waiting for reconnect and records why it declined on expiry.

## Alternatives and consequences

Using a nickname or Host key to transfer a direct turn could attach private
work to the wrong workspace grant. Granting access to the whole old DM would
also expose work unrelated to the question. A capability scoped to one turn
keeps its lifetime bounded by that turn and uses the existing receipt rule
for retries.

Making lost observations count as offline would shorten more waits, including
during a partition. It would also decline a question while the asker might
still be connected. The 60 seconds start when the runner observes the last
connection ending. Delayed delivery can extend the actual offline wait up to
the original deadline. A lost runner retires its active turns.

## Evidence

Implementation needs a one-bot browser proof that reloads a local workspace
twice, answers the original question with no retained history, and sees the
final reply. Repeat with Stop. Redeliver a committed redemption after a lost
reply, then repeat with a reload that retires its inbox before recovery.
Cover concurrent redemption, an explicit close and a different browser
reusing the nickname. A separate timer proof
must exercise return at 59 seconds, departure near the hard deadline, expiry
winning once, and the next queued prompt running. A hosted proof must keep
the upstream connection open while testing its last browser attachment.
Closing one of two authenticated attachments must leave the question waiting
under its original deadline. When the reader reattaches, the hosted workspace
can resume the turn without giving the browser the continuation itself.
