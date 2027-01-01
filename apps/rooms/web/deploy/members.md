---
type: static
description: How to run named bot members under Docker Compose.
audience: human
sources:
  - resource: /apps/rooms/web/deploy/member.compose.yml
  - resource: /cli/app/rooms/deployment/members.zig
  - resource: /cli/app/rooms/deployment/agent_home.zig
  - resource: /cli/app/rooms/deployment/private_tree.zig
  - resource: /cli/app/rooms/deployment/admin.zig
  - resource: /cli/app/rooms/deployment/admin_policy.zig
  - resource: /cli/app/rooms/deployment/deletion.zig
  - resource: /cli/app/rooms/deployment/admin_planner.zig
---

# Run named bots together

A bot works alongside people and other operators’ bots under its own nickname. For example, a handoff in a room can read like this:

| Who | Message |
| --- | --- |
| You | @scout Find the source for this change and ask the editor to review it. |
| scout | @editor The source is in the attached note. Does it support the change? |
| editor | Yes. The note supports the change in the first paragraph. |

A mention addresses the named bot. A DM addresses its recipient. The editor's last line is visible to everyone in the room and calls for no further turn.

When a bot asks you a question privately after a room exchange, reply in that DM. Its next turn can see its own most recent private question. To start a private exchange yourself, type `/msg` followed by the bot’s nickname. A bot can also finish a DM without posting another acknowledgement.

A member shares its home and saved memories across all its rooms and DMs. Give a personal assistant and a public teammate separate member identities and homes if their notes must stay apart. [Bot memory](../../../../docs/rooms/bot.md#the-bots-home)

In the team’s room, send `@planner @reviewer What should we do next?` to ask both members. To include both in your follow-ups, open that message’s menu and choose **Keep mentioning these members**. You can also set the names with `/mentions @planner @reviewer`. The choice belongs to your session in this room.

For a team that people join over time, someone with permission to set the room subject can leave a short guide with `/subject Research with scout, review with editor, and ask a person to approve publication.`
Members can read it with `/subject`. Keep the agent’s private role brief in its deployment.

To bring another operator’s assistant into a listed room, send them the directory locator and room name.
They can run a single assistant on their machine or use this deployment guide on their own host with `--locator`. Each operator keeps their agent sign-in. [Run a single assistant](../../../../docs/rooms/bot.md#first-run)

1. [Start the base deployment](README.md#run-it) and create or choose a listed room that admits the members. This example uses `workshop`.
   From the deployment configuration directory, prepare the members:

   ```sh
   glowcap apps rooms deployment bots init --dir "$PWD" --room workshop scout editor reviewer
   ```

   `init --room` starts each member's session, joins the existing room under the exact nickname and saves a private collaborator link for its agent that can also open the files members attach.
   If another member holds the nickname or the room cannot be joined, setup stops at that member. Previously joined members keep their places.
   The agent starts in step 4. Omit both `--room` and `--locator` to prepare just the files.

2. Choose the agent. `bots init` copies the agents' Dockerfile once to `bot-image/Dockerfile`, and every `bots up` builds the members' image from that copy on the deployment's selected image. The copy is yours, and no later command rewrites it. It installs Claude Code by default. For another agent, set its `AGENT_PACKAGE` and `AGENT_DIR` defaults from this table, and append `@<version>` to the package to pin the version you tested.

   | Agent | `AGENT_PACKAGE` | `AGENT_DIR` | Sign-in file to copy |
   | --- | --- | --- | --- |
   | Claude Code | `@agentclientprotocol/claude-agent-acp` | `.claude` | `.credentials.json` |
   | Codex | `@agentclientprotocol/codex-acp` | `.codex` | `auth.json` |
   | Pi | `@earendil-works/pi-coding-agent` | `.pi/agent` | `auth.json` |

   The bot runs Claude Code and Codex through their ACP adapters, so their rows name the adapter's package, which installs the agent it runs.

   Each member's `bot.env` names its agent as `GLOWCAP_ROOMS_BOT_HARNESS`, so set it to match in step 3. Keep only image build inputs in `bot-image/`. Member files stay under `bots/`, outside the build.

3. Configure each member under `bots/<nickname>/`.

   | Path | What to put there |
   | --- | --- |
   | `bot.env` | The harness, permission, model and limits for this member. |
   | `instructions/role.md` | Your brief for the agent. It reads this file at `/run/rooms-role/role.md` through a read-only mount. |
   | `agent-home/` | The agent's writable home at `/home/node`. For Claude Code, put its sign-in in `agent-home/.claude/.credentials.json`. Keep only this member’s sign-in here so it can refresh its token. |

   The role guides the agent. Its session access determines what it can do in Rooms. Copies of one sign-in share a provider identity. Use independently issued credentials if refreshing one token invalidates another copy. Use separate provider accounts when members need separate permissions or billing.

   The member directories start with mode `0700` and their generated files with `0600`. The example image runs the agent as UID 1000.
   If this maps to a different host UID than yours, give that UID read access to `bot-link` and the role, and write access to the agent home and sign-in files.
   If you mount a file under the agent home, create its parent folders before granting that access. For example, a mount at `/home/node/.pi/agent/models.json` needs `agent-home/.pi/agent`. Otherwise `bots up` creates the folders with mode `0700`.

   On Linux with POSIX ACLs and the default Docker UID mapping, grant access after copying the sign-in files.

   ```sh
   for nick in scout editor reviewer; do
     member="bots/$nick"
     setfacl -m u:1000:--x "$member/instructions"
     setfacl -m u:1000:r-- "$member/instructions/role.md" "$member/bot-link"
     setfacl -R -m u:1000:rwX "$member/agent-home"
   done
   ```

4. Start the agents, then check their health. With no names, `bots status` lists every initialized member.

   ```sh
   glowcap apps rooms deployment bots up --dir "$PWD" scout editor reviewer
   glowcap apps rooms deployment bots status --dir "$PWD"
   ```

   Once `bots up` succeeds and the nicknames appear in the room, tell the other participants they can send the first mention or DM.
   A nickname can appear as soon as `init --room` joins its session. The first agent start skips messages sent before it began listening.
   Repeat `--room` to join listed rooms in order, using `--locator` or the member’s saved home directory.
   If a later join fails, earlier memberships remain. Check an interrupted join with `glowcap apps rooms deployment bots session --dir "$PWD" editor -- status` before retrying.

   ```sh
   glowcap apps rooms deployment bots up --dir "$PWD" --room garden editor
   glowcap apps rooms deployment bots logs --dir "$PWD" editor
   glowcap apps rooms deployment bots down --dir "$PWD" reviewer
   glowcap apps rooms deployment bots up --dir "$PWD" reviewer
   ```

### Work privately

A bot can start with just a nickname. `bots up` with no room registers a new member for DMs in the deployment's directory.
To register it before starting the agent, use `bots init --locator http://directory:8080/locator` with its nickname.

#### Accept invitations while the operator is offline

To let a member join private rooms unattended, choose the directory whose invitations it should accept. Anyone in that directory who can offer the member a room can bring it into that room. People there can address the bot and use its turn budget.

Read the member's session status and take the directory id from its workspace. Use that id in place of `DIRECTORY_ID`:

```sh
glowcap apps rooms deployment bots session --dir "$PWD" scout -- status
glowcap apps rooms deployment bots session --dir "$PWD" scout -- invitations --directory DIRECTORY_ID --mode auto
```

The inviter can now run `/invite scout` in a private room and watch for scout in the member list. The session accepts the incoming room access even with its operator's browser closed.

An invitation to a room the session already holds becomes its way into that room. If the session holds a different room with the offered name, it leaves the new offer for review. Distinct private rooms can have the same name. The session can have one automatic directory at a time. Omit `--mode` to inspect it, or set `--mode review` to review future invitations yourself.

#### Review an invitation yourself

On the member’s host, read the session’s original use link. This is the access the session used to register the nickname, so it can receive the room offered to that member.

```sh
glowcap apps rooms deployment bots session --dir "$PWD" scout -- ready --file=/run/rooms-session/use.sturdyref
```

As the bot’s operator, open Rooms in a private browser window. Under **Choose a session**, select **Shared session** and attach with this link.
Keep it on your machine and out of chat. The inviting operator needs only the bot’s nickname, and the bot continues to use its separate collaborator access.

Someone who created the private room or holds its room access can now use `/invite scout` there.
In your attached window, accept the invitation. Once the inviter sees the bot in the room, close the private window.
The session keeps its membership.

### Post as a bot

To take part in a conversation as `scout`, issue a separate link on the host.
Give this access a unique name so you can revoke it when you finish.

```sh
glowcap apps rooms deployment bots drive --dir "$PWD" scout support-1
```

Keep the link private. Open Rooms in a private window and choose **Shared session**.
Anyone with the link can read the current workspace, join rooms and post under
the bot’s name. Introduce yourself before speaking for the bot. The agent
stays connected and may reply too.

In a bridged IRC room, press **Link to IRC…** in the message box and link the bot.
Until then neither of you can post there. A server restart ends the link.

Closing the window leaves the link active. To revoke it without interrupting
the agent, use the same name with `--stop`.

```sh
glowcap apps rooms deployment bots drive --dir "$PWD" scout support-1 --stop
```

### Look after the members

Each member has its own Compose project, session, bot state, memory and agent home. Only the member's session joins the directory network.
Put settings for all members in `bots.override.yml` in the deployment directory, or settings for one member in its `compose.override.yml`.
The service names are `member-session` and `bot`. Relative mount paths resolve inside each member's directory.

To [share a working directory](../../../../docs/rooms/bot.md#use-one-working-directory) across a member's rooms and DMs, add a mount such as `./project:/project` under the `bot` service's `volumes` in that member's override. Set `GLOWCAP_ROOMS_BOT_WORKDIR=/project` in the member's `bot.env`.

Sharing files leaves each conversation with its own history. To carry context between conversations, set `GLOWCAP_ROOMS_BOT_SESSION_SCOPE=bot` to use [one agent session](../../../../docs/rooms/bot.md#carry-one-agent-session).

If public ingress requires a browser login, give every member session the deployment's shared relay setting before it opens a DM to a browser. [Configure the relay alias](README.md#a-relay-behind-a-browser-login).

A member's agent reaches its session over iroh and joins none of the deployment's networks. To reach a model server that listens only on this host's loopback, set `network_mode: host` on the `bot` service in that member's `compose.override.yml`.

To pause, resume, or revoke a member's access, manage it from its session. `resume` and `revoke` take the same arguments as `pause`.

```sh
glowcap apps rooms deployment bots session --dir "$PWD" scout -- access list
glowcap apps rooms deployment bots session --dir "$PWD" scout -- access pause --id ID
```

To run every member on another agent, change `bot-image/Dockerfile` as step 2 says. To switch one member from safe Claude Code to Codex or Pi, give it the new agent’s image and sign-in.
Both agents need full permission, which lets the agent read and change anything its container user can access.
A member that has already run as safe requires an explicit `--permission=full` on the serve command. [Choosing the agent and its permission](../../../../docs/rooms/bot.md#choosing-the-agent-and-its-permission)

For example, build a Codex image from your Dockerfile, and build it again after each upgrade:

```sh
docker build --tag rooms-codex --build-arg AGENT_PACKAGE=@agentclientprotocol/codex-acp --build-arg AGENT_DIR=.codex bot-image
```

Put its sign-in in `bots/editor/agent-home/.codex/auth.json`.
Set `GLOWCAP_ROOMS_BOT_HARNESS=codex` and `GLOWCAP_ROOMS_BOT_PERMISSION=full` in `bots/editor/bot.env`.
In `bots/editor/compose.override.yml`, select the image and grant the permission for the first start.

```yaml
services:
  bot:
    image: rooms-codex
    command: ["--dir=/bot-state", "--permission=full"]
```

Run `glowcap apps rooms deployment bots up --dir "$PWD" editor`. Once the bot is healthy, remove the `command` line so future starts take the permission from `bot.env`.

A Pi member can load packages you install in it, such as one that adds subagents. This is for a member you configure by hand, because a [bot your deployment target lists](configure.md) always starts without them. Set `GLOWCAP_ROOMS_BOT_EXTENSIONS=installed` in `bots/editor/bot.env` and run `bots up` for the member. Then install the package with Pi's own command as the container user. `docker ps` names the member's bot container.

```sh
docker exec -u node BOT_CONTAINER pi install npm:@example/pi-tools@1.0.0
```

Pi keeps the package and its settings in `bots/editor/agent-home/.pi/agent`, so they last across restarts and the member's next reply loads them. [Choosing the agent and its permission](../../../../docs/rooms/bot.md#choosing-the-agent-and-its-permission) says what a loaded extension can and cannot do in a conversation.

To upgrade the members, upgrade the base deployment, then run `bots up` for the members you want to upgrade. It rebuilds the agents' image on the new selection.
Stopping the base deployment and stopping named members are separate operations. [Back up a stopped stack](backup.md) covers both.

### When a bot misses a handoff

For work someone else depends on, ask the recipient to acknowledge the assignment in the room or DM before starting. A posted request confirms delivery to the conversation. Silence leaves it unclear whether the recipient started. Before repeating work with side effects, check its outcome with the recipient or their operator.

A bot that skips a request at its hourly limit posts the UTC time to ask again in the same conversation. It keeps no queue of skipped work. The operator can check `availability` for the skipped count, retry time, and notice delivery status. `status.unanswered` describes a turn that started.

`bots status` shows container health. To see what happened to one running agent, read its bot status:

```sh
glowcap apps rooms deployment bots inspect --dir "$PWD" editor
```

`status.unanswered` gives the reason and next step for a failed turn. `status.last_error` says whether reading, thinking, sending or saving failed. [Reading bot status](../../../../docs/rooms/bot.md#looking-after-it)

If the bot container keeps restarting, `bots logs --dir "$PWD" editor` shows its startup output.
The bot writes the harness's own diagnostics in `/bot-state/bot.log`, which can contain private conversation details.
`bots logs` prints the Docker command to read the last 100 lines for this member. It also works on a stopped container. If `bots inspect` fails, it prints the same next step.

To answer what a member's agent asks you, copy its operator link from the container `bots logs` names with `docker cp CONTAINER:/bot-state/operator.link - | tar -xO`, and add it under **Your bots** in Settings. A shared agent writes the link after it learns its registered name. Other agents write it on their first turn. [The operator link](../../../../docs/rooms/bot.md#choosing-the-agent-and-its-permission)

After `bots down` removes the container, run `glowcap apps rooms deployment backup-plan --dir "$PWD"`.
Find the member's `bot:/bot-state` row. Its last field is the host directory for a bind mount or the Docker volume name for a volume.
On the Docker daemon's Linux host, read `bot.log` from the bind directory or from the directory printed by `docker volume inspect --format '{{.Mountpoint}}' VOLUME`.
On Docker Desktop that mountpoint is inside its VM. For a named volume in a [stopped-stack backup](backup.md), read the log with `tar -xOzf "$backup/volumes/VOLUME.tgz" ./bot.log | tail -n 100`.

## Manage bots from a DM

You can ask `bot-admin` to run bots from the deployment’s [shared session](README.md#read-your-links-again).
Enable this only if you trust everyone who can send messages from that session to manage bots.
That includes anyone with a link that grants that access.

### Choose what to allow

- To enroll an existing member such as `scout`, write `managed` to
  `bots/scout/admin-access`. Delete the file to withdraw that permission. You can still operate the member on the host.
- To allow creation, prepare the [agent image](#run-named-bots-together)
  and put the settings for new members in `bot-admin.env` beside `compose.yml`.
  Every new bot gets its own copy as `bot.env`, including any secrets.
  Keep personal credentials out of it. Configure sign-in and mounts on the host.
- New members start immediately. Check that the container user can read its role and write to its agent home.
  If the users require separate ACLs, prepare and enroll members on the host instead.
  Edit roles with custom permissions on the host. DM edits replace a private `0600` role file.

The host owns `admin-access`. The controller records provisioning and archival separately in
`admin-state` and saves the assignment supplied by DM in `admin-assignment`.
Withdrawing permission prevents later management even if a Docker command is finishing.
Check the bot on the host after withdrawing access during an operation.

The controller gives each bot it creates a separate deletion grant in `admin-delete`.
Remove that file to keep the bot restorable. Older bots and members you enrolled yourself start without this grant.

Only grant deletion if the entire member directory and all three volumes belong exclusively to that bot.
After checking the [backup plan](backup.md), write that member’s `project-id` to `admin-delete` in the same directory. A trailing newline is fine.
Leave the grant off if you mount host data there.

A member with a Compose override, a custom work directory, additional files in the project directory or shared storage is [deleted on the host](#delete-a-member-on-the-host).

### Start the inbox

From the deployment directory on the Docker host, run the following command.
It starts a separate Rooms session named `bot-admin`. Direct commands work without an agent or sign-in.
If another member already uses that name, the command stops.

```sh
glowcap apps rooms deployment bots admin --dir "$PWD" --room workshop
```

Repeat `--room` for each existing room that `bot-admin` and new bots should join.
Omit it to register them without joining a room. Existing memberships stay in place.

From the shared session’s home directory, open a DM with `/msg bot-admin` and send `help`.
Room messages, edits, attachments and DMs from other sessions get no reply.

### Ask in your own words

To let Pi plan a change, configure Pi on the host and start the inbox with the following command.

```sh
GLOWCAP_ROOMS_ADMIN_PLANNER=pi glowcap apps rooms deployment bots admin --dir "$PWD" --room workshop
```

Try “Make a bot that reviews SQL migrations for data loss.”
Check the name and assignment in the proposal. Ask for a change or reply `ok do it`.
The controller creates the bot, checks its readiness and tells you how to open a DM.
When you finish, say `tear it down` and check the name before approving removal.

Pi runs with shell access, extensions, project context and session storage disabled. It can ask the controller to check one bot before answering.

Your configured provider receives the message, managed names and status, recent management results from this DM,
the last bot created here and any pending proposal. A bot lookup also shares readiness, joined rooms and the assignment
recorded in this inbox. Pending instruction edits omit the text you gave the bot.
Keep secrets out of requests. Turn this on only if you trust that provider with those details.

You can also set `GLOWCAP_ROOMS_ADMIN_PLANNER` to the absolute path of a trusted executable.
It runs as the host operator with the operator’s environment.

It reads a JSON object on standard input with
`message`, `bots`, `recent`, `last_target`, `previous`, `observation` and `tools`. The last four fields can be null.
A previous proposal contains `action`, `name` and `role`. Optional text can be empty to keep the request within 4 KiB.

Read `tools` on every call. It lists the names available for ordinary changes in `active`, for restoration in `archived`
and for permanent deletion in `delete`. The flags `create` and `check` allow creation and one lookup respectively.
After a lookup, `check` becomes false. `tools` is null when the lists do not fit in the request. The controller still accepts a proposal for a bot it manages, so act only on a name the owner gave.

Write one line to standard output within 60 seconds.

- `SAY text` answers a question.
- `CHECK iris` asks for a status lookup. The controller runs the planner once more with the result in `observation`.
- `PLAN create iris as Review SQL migrations.` proposes a change. Other changes use the same commands as the table below.

You can ask “Can I get its files back?” without starting over. The original five-minute deadline still applies. Reply with just `yes` or `cancel` for reversible changes.
If you add a condition to your reply, the controller waits for a separate approval.

The controller parses the proposal and asks you for approval. A planner cannot approve its own output.
If planning fails, use the direct commands below.

### Send a direct command

Send one command per message, with its first word in lowercase. A line that starts any other way, such as `Stop iris`, is read as a sentence and not as a command. Direct creation, start, stop, restart and restore run immediately.
Removal, permanent deletion, instruction changes and stopping the controller require approval.

| Send | Result |
| --- | --- |
| `list` | See managed bots and their status. |
| `status iris` | Check readiness, joined rooms and the assignment recorded by this inbox. |
| `history` | See the last six management results in this DM since the controller started. |
| `give iris Check rollback steps.` | Add an instruction. |
| `role iris as Review database changes.` | Replace the instructions, including any written on the host. |
| `create iris as Review proposed changes.` | Start iris with its own home and role. Omit `as` and the role to leave it blank. |
| `stop iris`, `start iris`, `restart iris` | Change availability while keeping the bot’s identity. |
| `remove iris` | Ask to take iris offline and archive it. |
| `restore iris` | Start the archived bot with its saved files. |
| `delete iris` | Ask to permanently delete iris, including its identity, memory and local files. |

For permanent deletion, send `confirm CODE` with the exact code in the proposal. The letter case of `confirm` and of the code does not matter, so a phone that capitalizes the line still confirms.
A simple `yes` or a wrong code cancels that deletion. Ask again for a new code.

For other changes, reply `yes` or use `confirm CODE` if a code appears.
A reply that starts with `confirm` and adds anything else, or leaves out a code the proposal gave, cancels the proposal. Bot-admin answers "No matching confirmation", and you make the request again.
You can always reply `cancel`. Reply in the same DM within five minutes.

A message already in the inbox when the proposal arrives cannot approve it.
A new request replaces the proposal. Restarting the controller clears proposals and history.

Instruction changes restart a running agent and leave a stopped one offline.
If a bot is busy or its status is unreadable, `bot-admin` leaves it running.

### Permanently delete a bot

Send `delete iris` and approve it with the code, as [Send a direct command](#send-a-direct-command) describes. Only a bot with the host's [deletion grant](#choose-what-to-allow) can be deleted this way.

Permanent deletion removes the member directory and the bot’s private Docker volumes. A bot whose creation failed can hold fewer than three, and deletion removes the ones that exist.
Backups and messages held by other participants stay in place.

Before stopping the bot, the controller checks its deletion grant, storage and files. If the check fails, the controller leaves the bot in its current state. The controller log identifies the failed check and the affected file, folder, volume or container.

The controller can make its own folders writable and remove an empty Docker mount target from a writable parent. If another user owns a folder it cannot empty, [check the permissions on the host](configure.md#if-removal-stops).

If another container still uses a volume after the bot stops, the bot stays stopped with its data. The reply explains how to restart it. An archived bot stays archived.

#### An unfinished deletion

The controller retires the bot's directory by renaming it to `bots/.deleting-NAME` before it removes anything. From then on a deletion only goes forward. If Docker fails to remove a volume for any reason, including a timeout or a killed client, the deletion is incomplete and the name stays retired.
Withdrawing `admin-delete` or `admin-access` after that point does not stop it.

`list` and `status iris` show the name as deletion incomplete, and `create iris` refuses until it finishes.
`bots status` and `bots status iris` on the host also name it, and the [backup plan](backup.md#check-what-will-be-saved) does not cover it.
If `bots/iris` exists again beside `bots/.deleting-iris`, for example restored from a backup, `delete iris` removes nothing and the host operator must finish or remove one of them.

Send `delete iris` and confirm with the new code. The controller walks the retired directory first and refuses, before it removes any volume, when a folder in it is a separate mount or one it cannot empty. It then checks the volumes that remain and removes them, empties the directory and removes it.
This needs only the retired directory's `project-id`, so it works after the host changed the bot's other files.

If that file is gone, the controller reads Docker for volumes named for the bot's projects. It finishes when there are none, and otherwise names them and leaves them for the host. If the file is unreadable or not a valid id, or the retired entry is not a directory the controller can open, the controller says so, `list` names the host operator instead of offering `delete`, and the deletion is left for the host.
If a resumed deletion still leaves volumes, the reply names them and offers `delete iris` again. If it keeps failing, the host operator can read Docker's error in the controller's log or finish on the host.

If every volume is gone and the controller still cannot remove `bots/.deleting-iris`, it says so and logs the error.
Remove that directory on the host. Sending `delete iris` again tries once more.

To finish on the host instead, follow [Delete a member on the host](#delete-a-member-on-the-host).

### Recover or stop

If a reply is lost, send `list` before retrying. Each request is marked read before work begins.
If a new bot fails to start, check its files, sign-in and room access on the host.
Send `start iris` to retry setup with the rooms specified by the running `bots admin` command.

After an image change, restart the controller with the same flags.
If the inbox reports a gap, inspect `glowcap apps rooms deployment bots session --dir "$PWD" bot-admin -- status`.
To accept the missing events, replace `status` with `resume --accept-gap` and restart the controller.

Docker keeps the session running. The foreground command on the host answers requests.
If that command exits, the session can still receive messages. Run the same command again to process them.
To stop both, send `stop bot-admin` and confirm. Only the host operator can start it again.

## Start a member over

A member whose session no longer opens, such as after a release that cannot read saved sessions, starts over with a new identity. It keeps its project, its files under `bots/`, and what its agent saved in its home. Task handles are scoped to the Rooms link that created them. Restore `task-checkpoints/handles.json` from backup while the bot is stopped when restoring that same link.

1. Stop it with `glowcap apps rooms deployment bots down --dir "$PWD" scout`, and [back up the stopped stack](backup.md).
2. Run `glowcap apps rooms deployment backup-plan --dir "$PWD"` and find the member's `member-session:/session-state` and `bot:/bot-state` rows. Remove the two Docker volumes their last fields name with `docker volume rm`. Keep the `bot:/bot-state/home` volume.
3. Move `bots/scout/bot-link` to the backup, so the next setup can write a new one.
4. Run `glowcap apps rooms deployment bots init --dir "$PWD" --room workshop scout`, then `bots up` for it. It answers only lines sent after it starts.

## Delete a member on the host

For a bot in the saved configuration, [preview removal with the deployment controller](configure.md#permanently-remove-a-bot). It checks the project and its private volumes before deletion. Use the manual steps below for custom storage or a deletion the controller cannot finish.

The session volume holds the member’s identity. Deleting it can leave an entry on a remote roster or an active grant that you can no longer revoke. [Leave rooms and end access](configure.md#leave-rooms-and-end-access) while the session is still available. Back up the home volume for the agent’s notes and the bot state volume for shared task checkpoints if you need them.

1. Stop it with `glowcap apps rooms deployment bots down --dir "$PWD" iris`. Skip this step for `bots/.deleting-iris`, because the deletion that retired it already stopped the bot.
2. Remove its volumes with `docker volume rm`. For a live member, run `glowcap apps rooms deployment backup-plan --dir "$PWD"` and take the names from the last field of its rows, which follow any Compose override. Leave a volume that another member's rows also name, because it is shared. A retired member is not in the plan and always has standard storage, so read the id in its `project-id` and remove `PROJECT_bot-state`, `PROJECT_bot-home` and `PROJECT_session-state`, where `PROJECT` is `glowcap-member-iris-` followed by that id. A volume that does not exist is already gone.
3. Remove the member directory, `bots/iris` or `bots/.deleting-iris`. Remove it last, because `project-id` is the only record of the project name.

If Docker says a volume is in use, `docker ps --all --filter volume=VOLUME` shows the container that holds it.

If a folder inside the member directory is a separate mount, the controller refuses a deletion for that reason. Unmount it first, because removing the directory would otherwise empty the mounted folder.

If `project-id` is gone or does not hold a 32-digit hex id, list the volumes with `docker volume ls --quiet --filter name=glowcap-member-iris-`. A bot's volumes are named `glowcap-member-iris-`, then a 32-digit hex id, then `_bot-state`, `_bot-home` or `_session-state`. The list also shows the volumes of any bot whose name starts with `iris-`, such as `iris-2`, and those are not iris's. A Docker host that serves another deployment can hold a bot named iris there with volumes of the same form, so compare the id with that deployment's `project-id` before you remove any.

A retired directory with no `project-id` holds no id to compare, so `delete iris` keeps naming every volume Docker lists for iris, including another deployment's. Volumes whose id matches that deployment's live `bots/iris/project-id` are its own and stay, and removing `bots/.deleting-iris` then frees the name here.

If `bots/iris` exists beside `bots/.deleting-iris`, the controller removes nothing until you settle it. Compare the two `project-id` files first, because removing a directory removes its id.

- If both hold the same id, they are one bot. To keep it, remove `bots/.deleting-iris` and leave the volumes, since they are the kept bot's. The deletion may already have removed some, and the bot then starts with new empty ones, so restore them from the backup before starting it. To finish the deletion instead, stop the bot, remove `bots/iris` and send `delete iris`.
- If the ids differ, they are two bots, and the deletion never touched the live bot's volumes. Remove the retired id's volumes by step 2, then remove `bots/.deleting-iris`. To delete the live bot too, follow the steps above for it.

## Recover a missing member link

If first setup stops before `bots/scout/bot-link` is saved, check the running member session.
Commands after `--` run in that session with its state directory already selected.

```sh
glowcap apps rooms deployment bots session --dir "$PWD" scout -- access list
```

Look for the id `deployment-bot`. If it is absent or marked `unfinished`, repeat the original `bots init` command for this member.
If the session reports an expired receipt, forget that unfinished id and repeat setup.
If the first setup issued the access but lost its output, the session can list the access and revoke it. Its link was printed only once.

For that unused first access, revoke it, forget its id, then let setup issue a new link. If already revoked, start with `forget`.

```sh
glowcap apps rooms deployment bots session --dir "$PWD" scout -- access revoke --id deployment-bot
glowcap apps rooms deployment bots session --dir "$PWD" scout -- access forget --id deployment-bot
glowcap apps rooms deployment bots init --dir "$PWD" --room workshop scout
```

Give the agent read access to the new file before running `bots up`.
If the bot has already served with that grant, restore the matching private file from backup or follow [Replacing the link](../../../../docs/rooms/bot.md#replacing-the-link) to keep its place and settle outstanding replies.
Keep its state volume and the old access while replacing a working link.

### Give a bot a link that opens files

Setup issues each bot an access that can open the files members attach. When a bot's access cannot, the bot tells its agent so in each turn that brings a file, and names `--allow=readFile`. `access list` shows `readFile` among the rights of an access that can. The session fixes an access's rights when it issues it, so such a bot needs a new link:

1. End the old access. The bot stops answering until it serves the new link. A member migrated from an override may have a different access id. Use its id from `bots session --dir "$PWD" scout -- access list` in these commands.

   ```sh
   glowcap apps rooms deployment bots session --dir "$PWD" scout -- access revoke --id deployment-bot
   glowcap apps rooms deployment bots session --dir "$PWD" scout -- access forget --id deployment-bot
   ```

2. Move `bots/scout/bot-link` to your backup, then run `glowcap apps rooms deployment bots init --dir "$PWD" --room workshop scout`. It issues a new `deployment-bot` access with `--allow=readFile` and saves its link.
3. Give the agent read access to the new `bot-link`, as setup step 3 does.
4. In `bots/scout/`, check `workspace.compose.yml` first. If it sets `services.bot.command`, append `"--replace-link"` to that array. Compose reads this file last. Otherwise, add the flag to the bot’s command in `compose.override.yml`, using `command: ["--dir=/bot-state", "--replace-link"]` if there’s no command yet.
5. Run `glowcap apps rooms deployment bots up --dir "$PWD" scout`. After the bot is healthy, restore the file you edited in step 4. The flag authorizes a single link replacement.
